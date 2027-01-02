set -e
set -u

# Names in parentheses with a space before the cursor, and an import without a
# module name, crashed the server.
../../bin/dcd-client $1 file.d -c59 > /dev/null
../../bin/dcd-client $1 file.d -c102 > /dev/null
../../bin/dcd-client $1 file.d -c135 > /dev/null
../../bin/dcd-client $1 file.d -c167 > /dev/null

# The server must still answer, also for the start of a name in parentheses
../../bin/dcd-client $1 file.d -c196 > actual.txt
diff actual.txt expected.txt --strip-trailing-cr
