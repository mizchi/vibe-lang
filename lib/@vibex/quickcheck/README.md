# @vibex/quickcheck

Property tests: say what should hold for every value, and let the package look
for a value it does not hold for. A failure is shrunk to a simple case and
prints a token that replays it. Experimental: names and signatures may change.

## A failure

```vibe
import @vibex/quickcheck { check_int_array, fail_msg }

fn all_small(_ xs: Array[Int]) -> Bool {
  Array::all(xs, f = (x) -> x <= 100)
}

test "no item is over 100" {
  let result = check_int_array(name = "small", seed = 1, count = 100, max_len = 10, prop = all_small)
  assert_eq(fail_msg(result), "")
}
```

`fail_msg` is empty for a property that held for all `count` cases, so the
assertion prints the report of one that did not:

```text
small: failed for [101]
  shrunk from iteration 1 in 79 runs
  to run this case first, add: replay = "qc1-1s90-tmka"
```

The case that was found first was a longer list. Shrinking left out what the
failure does not need and lowered what it does, so 101 is the smallest number
that breaks this property.

Shrinking runs the property up to 2000 times. A report that reached the limit
says so:

```text
  shrinking iteration 0 stopped at its limit of 2000 runs, so a simpler case may exist
```

## A replay

Add the token to the check:

```vibe
import @vibex/quickcheck { check_int_array, fail_msg }

fn all_small(_ xs: Array[Int]) -> Bool {
  Array::all(xs, f = (x) -> x <= 100)
}

test "no item is over 100" {
  let result = check_int_array(name = "small", seed = 1, count = 100, max_len = 10, prop = all_small, replay = "qc1-1s90-tmka")
  assert_eq(fail_msg(result), "")
}
```

The property now runs once, on `[101]`:

```text
small: failed for [101]
  replayed from "qc1-1s90-tmka"
```

Once that case passes, the check goes on to its `count` cases as before. A
token left in the test therefore keeps testing the case it was made for.

A token belongs to the generator that made it. One that was copied wrong, comes
from another version of the package, or no longer fits the generator is refused
with a message, and the property does not run:

```text
small: cannot replay "qc1-1s90": it is not a whole token; copy all of it from the failure, or leave `replay` out to look for the case again
```

## Your own generator

A generator is a function that performs `Random`. Build a value from the
`gen_*` functions as you would from any others; a value that depends on an
earlier one needs nothing more. `check_prop` takes the generator and a function
that shows its values, and shrinks them with no code of yours.

```vibe
import @vibex/quickcheck { Random, check_prop, fail_msg, gen_array, gen_int_range, gen_string }

struct Order {
  id: String;
  amounts: Array[Int];
  /// An index into `amounts`.
  refunded: Int
}

fn gen_order() -> Order with Random {
  let amounts = gen_array(max_len = 5, item = () -> gen_int_range(lo = 1, hi = 500))
  Order::{ id: gen_string(8), amounts: amounts, refunded: gen_int_range(lo = 0, hi = Array::length(amounts)) }
}

fn show_order(o: Order) -> String {
  "\{o.id} \{o.amounts} \{o.refunded}"
}

test "a refund is for an amount of its order" {
  let result = check_prop(name = "refund", seed = 1, count = 100, gen = gen_order, show = show_order, prop = (o: Order) -> o.refunded < Array::length(o.amounts))
  assert_eq(fail_msg(result), "")
}
```

This one finds the order that has no amounts:

```text
refund: failed for  [] 0
```

- Draw only through `Random`. A generator that reads a clock or a counter of its
  own cannot be shrunk or replayed.
- 0 is the simplest number, and of a range without it the number closest to 0.
  `false` is simpler than `true`, and a shorter array than a longer one.
- A generator in a `let` needs its row written out: `let gen = () -> Int with
  Random { .. }`. Written in place, as `item` above, it does not.
