# Модули — в порядке, в котором нужны друг другу.
SRC = sys.cpp codec.cpp rules.cpp config.cpp check.cpp index.cpp scan.cpp wire.cpp pull.cpp net.cpp main.cpp

mini-sync: $(SRC)
	$(CXX) -std=c++26 -fmodules -freflection -D_GLIBCXX_ASSERTIONS -O2 -flto=auto -Wall -Wextra -Wno-parentheses -o $@ -fsearch-include-path bits/std.cc $(SRC)
