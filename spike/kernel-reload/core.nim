## Shared stable core: types that cross the host/.so boundary.

type
  State* = object
    counter*: int
    total*: float
    tags*: seq[string]   # exercises ORC-managed allocation across the boundary
