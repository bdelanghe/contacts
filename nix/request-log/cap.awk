# Copies stdin to the file `out`, line by line, and caps it: once `out` passes `max` bytes it becomes `out`.1 (replacing the
# last one) and a new `out` starts. So the log never holds more than about 2 x max. Radicale's request log runs through this
# because launchd's StandardErrorPath only ever grows.
# usage: awk -v out=FILE -v max=BYTES -f cap.awk
BEGIN {
  if (out == "" || max + 0 <= 0) { print "cap.awk: set -v out=FILE -v max=BYTES" > "/dev/stderr"; exit 2 }
  # Start from the size already on disk, so a restart does not reset the count.
  size = 0
  while ((getline line < out) > 0) size += length(line) + 1
  close(out)
}
{
  print >> out
  fflush(out)
  size += length($0) + 1
  if (size >= max) {
    close(out)
    system("mv -f '" out "' '" out ".1'")
    size = 0
  }
}
