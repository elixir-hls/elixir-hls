"""Kernels of wires only (priv/wires_only.py): what each result is, and what is none."""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "priv"))
from wires_only import wires_only  # noqa: E402

failed = False


def check(label, body, want):
    global failed
    got = wires_only("module {\n  func.func @k(%arg0: i32, %arg1: i64) -> (i32, i32) {\n" + "".join(f"    {line}\n" for line in body) + "  }\n}\n")
    print(("ok   " if got == want else "FAIL ") + label, "" if got == want else got)
    failed |= got != want


check("an argument as it is, and a number", ["%c5_i32 = arith.constant 5 : i32", "return %arg0, %c5_i32 : i32, i32"], [[0, 32, False], [None, 5]])
check("narrowed and widened again, both ways", ["%0 = arith.trunci %arg0 : i32 to i8", "%1 = arith.extsi %0 : i8 to i32", "%2 = arith.extui %0 : i8 to i32", "return %1, %2 : i32, i32"],
      [[0, 8, True], [0, 8, False]])
check("the narrowest of several, whichever came first", ["%0 = arith.trunci %arg1 : i64 to i16", "%1 = arith.extsi %0 : i16 to i32", "%2 = arith.trunci %1 : i32 to i8", "%3 = arith.extui %2 : i8 to i32",
      "%4 = arith.trunci %1 : i32 to i20", "%5 = arith.extsi %4 : i20 to i32", "return %3, %5 : i32, i32"], [[1, 8, False], [1, 16, True]])
check("a sign's copies widened by zeros: not wires of one kind", ["%0 = arith.trunci %arg0 : i32 to i8", "%1 = arith.extsi %0 : i8 to i16", "%2 = arith.extui %1 : i16 to i32", "return %2, %2 : i32, i32"], None)
check("a number widened", ["%c-3_i8 = arith.constant -3 : i8", "%true = arith.constant true", "%0 = arith.extsi %c-3_i8 : i8 to i32", "%1 = arith.extui %true : i1 to i32", "return %0, %1 : i32, i32"],
      [[None, 0xFFFFFFFD], [None, 1]])
check("a sum: a circuit", ["%0 = arith.addi %arg0, %arg0 : i32", "return %0, %arg0 : i32, i32"], None)
check("more than one block: a circuit", ["cf.br ^bb1", "^bb1:", "return %arg0, %arg0 : i32, i32"], None)
sys.exit(1 if failed else 0)
