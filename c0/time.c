// Местное время: правила пояса из файла TZif или из строки POSIX.
#include "ms.h"

#define DAY 86400

// Месяц 0 — day считается от начала года с нуля, -1 — с единицы и без 29 февраля.
typedef struct { int month, week, day; i64 time; } Rule;
typedef struct { i64 off, dst_off; bool dst; Rule on, back; } Zone;

static i64 days(i64 y, int m, int d) {
    y -= m <= 2;
    i64 era = (y >= 0 ? y : y - 399) / 400, yoe = y - era * 400, doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
    return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468;
}
static void date(i64 day, i64 *y, int *m, int *d) {
    day += 719468;
    i64 era = (day >= 0 ? day : day - 146096) / 146097, doe = day - era * 146097;
    i64 yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100), mp = (5 * doy + 2) / 153;
    *d = doy - (153 * mp + 2) / 5 + 1;
    *m = mp < 10 ? mp + 3 : mp - 9;
    *y = yoe + era * 400 + (*m <= 2);
}
static i64 floor_day(i64 t) { return (t >= 0 ? t : t - DAY + 1) / DAY; }

static int number(const char **p) {
    int n = 0;
    for (; **p >= '0' && **p <= '9'; ++*p) n = min(n * 10 + **p - '0', 9999);
    return n;
}
static bool eat(const char **p, char c) {
    bool hit = **p == c;
    *p += hit;
    return hit;
}
// [+-]ч[:мм[:сс]]
static i64 hours(const char **p) {
    int sign = eat(p, '-') ? -1 : 1;
    eat(p, '+');
    i64 t = number(p) * 3600;
    for (int unit = 60; unit && eat(p, ':'); unit /= 60) t += number(p) * unit;
    return sign * t;
}
static bool skip_name(const char **p) {
    const char *from = *p;
    if (**p == '<') {
        *p += upto(*p, '>');
        eat(p, '>');
    } else {
        while ((**p | 32) >= 'a' && (**p | 32) <= 'z') ++*p;
    }
    return *p - from >= 3;
}
static bool parse_rule(const char **p, Rule *r) {
    *r = (Rule){ .time = 7200 };
    if (!eat(p, ',')) return false;
    if (eat(p, 'M')) {
        r->month = number(p);
        if (!eat(p, '.')) return false;
        r->week = number(p);
        if (!eat(p, '.')) return false;
        r->day = number(p);
        if (r->month < 1 || r->month > 12 || r->week < 1 || r->week > 5 || r->day > 6) return false;
    } else {
        r->month = eat(p, 'J') ? -1 : 0;
        r->day = number(p);
    }
    if (eat(p, '/')) r->time = hours(p);
    return true;
}
// Смещения в строке — к западу, у нас — к востоку.
static bool parse_zone(const char *p, Zone *z) {
    *z = (Zone){ 0 };
    if (!skip_name(&p) || !*p) return false;
    z->off = -hours(&p);
    if (!*p) return true;
    if (!skip_name(&p)) return false;
    z->dst = true;
    z->dst_off = *p && *p != ',' ? -hours(&p) : z->off + 3600;
    if (!*p) p = ",M3.2.0,M11.1.0";
    return parse_rule(&p, &z->on) && parse_rule(&p, &z->back);
}

static i64 rule_time(const Rule *r, i64 y) {
    if (r->month <= 0) {
        bool leap = y % 4 == 0 && y % 100 || y % 400 == 0;
        return (days(y, 1, 1) + r->day - (r->month < 0 && !(leap && r->day >= 60))) * DAY + r->time;
    }
    i64 first = days(y, r->month, 1), next = r->month == 12 ? days(y + 1, 1, 1) : days(y, r->month + 1, 1);
    // 1 января 1970 — четверг.
    i64 day = first + (r->day - (first + 4) % 7 + 7) % 7 + (r->week - 1) * 7;
    while (day >= next) day -= 7;
    return day * DAY + r->time;
}
static i64 zone_offset(const Zone *z, i64 t) {
    if (!z->dst) return z->off;
    i64 y;
    int m, d;
    date(floor_day(t + z->off), &y, &m, &d);
    i64 on = rule_time(&z->on, y) - z->off, back = rule_time(&z->back, y) - z->dst_off;
    bool summer = on < back ? t >= on && t < back : t >= on || t < back;
    return summer ? z->dst_off : z->off;
}

static u64 big(Cur *c, int n) {
    const u8 *p = get(c, n);
    u64 v = 0;
    for (int i = 0; i < n && !c->bad; i++) v = v << 8 | p[i];
    return v;
}

// Смещение из файла TZif на миг t.
static bool file_offset(const Buf *b, i64 t, i64 *off) {
    Cur c = { b->p, b->p + b->len, false };
    if (b->len < 44 || memcmp(c.p, "TZif", 4)) return false;
    int wide = 4;
    u64 leaps, times, types, chars, flags;
    for (;;) {
        u8 version = c.p[4];
        get(&c, 20);
        flags = big(&c, 4) + big(&c, 4), leaps = big(&c, 4), times = big(&c, 4), types = big(&c, 4), chars = big(&c, 4);
        if (wide == 8 || version < '2') break;
        // Дальше то же самое с временем в восемь байт.
        get(&c, times * 5 + types * 6 + chars + leaps * 8 + flags);
        if (c.bad || left(&c) < 44) return false;
        wide = 8;
    }
    const u8 *at = get(&c, times * wide), *kind = get(&c, times), *type = get(&c, types * 6);
    get(&c, chars + leaps * (wide + 4) + flags);
    if (c.bad || !types) return false;
    u64 i = times;
    while (i) {
        Cur one = { at + (i - 1) * wide, at + i * wide, false };
        i64 from = big(&one, wide);
        if (wide == 4) from = (int)from;
        if (from <= t) break;
        i--;
    }
    Zone z;
    // После последнего перехода действует строка в конце файла.
    if (i == times && wide == 8 && left(&c) > 2) {
        size_t n = left(&c) - 2;
        char rest[128];
        if (n < sizeof rest) {
            memcpy(rest, c.p + 1, n);
            rest[n] = 0;
            if (parse_zone(rest, &z)) {
                *off = zone_offset(&z, t);
                return true;
            }
        }
    }
    u8 k = i ? kind[i - 1] : 0;
    if (k >= types) return false;
    Cur one = { type + k * 6, type + k * 6 + 4, false };
    *off = (int)big(&one, 4);
    return true;
}

// Файл читается каждый раз: ноутбук мог переехать в другой пояс.
static i64 local_offset(i64 t) {
    const char *tz = getenv("TZ");
    char path[PATH];
    if (tz && *tz == ':') tz++;
    if (tz && !*tz) return 0;
    text(path, sizeof path, "%s%s", !tz || *tz == '/' ? "" : "/usr/share/zoneinfo/", tz ?: "/etc/localtime");
    Buf b = { 0 };
    i64 off = 0;
    Zone z;
    if (!(read_file(path, &b) && file_offset(&b, t, &off)) && tz && parse_zone(tz, &z)) off = zone_offset(&z, t);
    free_buf(&b);
    return off;
}

// ГГГГММДД-ЧЧММСС
void put_stamp(char out[16], i64 t) {
    i64 y, at = t + local_offset(t), day = floor_day(at), s = at - day * DAY;
    int m, d;
    date(day, &y, &m, &d);
    text(out, 16, "%04d%02d%02d-%02d%02d%02d", (int)y, m, d, (int)(s / 3600), (int)(s / 60 % 60), (int)(s % 60));
}
// -1 — это не метка.
i64 parse_stamp(const char *s) {
    int v[6], width[] = { 4, 2, 2, 2, 2, 2 };
    for (int i = 0; i < 6; i++) {
        v[i] = 0;
        if (i == 3 && *s++ != '-') return -1;
        for (int k = 0; k < width[i]; k++, s++) {
            if (*s < '0' || *s > '9') return -1;
            v[i] = v[i] * 10 + *s - '0';
        }
    }
    if (v[1] < 1 || v[1] > 12 || v[2] < 1 || v[2] > 31 || v[3] > 23 || v[4] > 59 || v[5] > 60) return -1;
    i64 local = days(v[0], v[1], v[2]) * DAY + v[3] * 3600 + v[4] * 60 + v[5];
    return local - local_offset(local - local_offset(local));
}
