set -e
set -u

# These receivers crashed the server: the type of `missing` isn't known,
# `p()` starts with the parenthesis of a call, `s[` ends with an open bracket.
../../bin/dcd-client $1 file.d -c86 > /dev/null
../../bin/dcd-client $1 file.d -c136 > /dev/null
../../bin/dcd-client $1 file.d -c175 > /dev/null

# The server must still answer
../../bin/dcd-client $1 file.d -c201 > actual.txt
diff actual.txt expected.txt --strip-trailing-cr
