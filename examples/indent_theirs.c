// This file is indented with two spaces, which a slice would normally be
// converted to. `indent theirs` keeps klib's tabs instead.

int sign(int value) {
  if (value < 0) {
    return -1;
  }
  if (value > 0) {
    return 1;
  }
  return 0;
}

int clamp(int value, int low, int high) {
  if (value < low) {
    return low;
  }
  if (value > high) {
    return high;
  }
  return value;
}

// copyv: https://github.com/attractivechaos/klib/blob/97a0fcb790b43b9e5da8994f4671021fec036f19/kbarena.c#L62-L84 indent theirs gf
