set -e
set -u

# Inherited members of a class whose base class module was still being
# cached when the class's module was cached (import cycle).
../../bin/dcd-client $1 file.d -I $PWD/ -c189 > actual1.txt
diff actual1.txt expected1.txt --strip-trailing-cr

../../bin/dcd-client $1 file.d -l -c231 > actual2.txt
printf "${TESTCWD}/cycle${SLASHSLASH}base.d\t62\n" > expected2.txt
diff actual2.txt expected2.txt --strip-trailing-cr
