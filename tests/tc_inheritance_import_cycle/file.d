// Base's module is imported first: its import cycle caches cycle.derived
// while cycle.base is still being cached.
import cycle.base;
import cycle.derived;

void test(Derived d)
{
	d.base
}

class Sub : Derived
{
	void test() { baseMethod(); }
}
