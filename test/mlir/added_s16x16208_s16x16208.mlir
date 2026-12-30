#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>, tensor<16208xi16>) -> tensor<16208xi16>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>, %arg2: tensor<16208xi16>):
    %0 = "arith.constant"() <{value = 32767 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = -32768 : i64}> : () -> i64
    %2 = "tensor.empty"() : () -> tensor<i64>
    %3 = "linalg.generic"(%2) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %4 = "linalg.generic"(%2) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %5 = "tensor.extract"(%3) : (tensor<i64>) -> i64
    %6 = "tensor.extract"(%4) : (tensor<i64>) -> i64
    %7 = "tensor.empty"() : () -> tensor<16208xi16>
    %8 = "linalg.generic"(%arg1, %arg2, %7) <{indexing_maps = [#map1, #map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg3: i16, %arg4: i16, %arg5: i16):
      %9 = "arith.extsi"(%arg4) : (i16) -> i64
      %10 = "arith.extsi"(%arg3) : (i16) -> i64
      %11 = "arith.addi"(%10, %9) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %12 = "arith.maxsi"(%5, %11) : (i64, i64) -> i64
      %13 = "arith.minsi"(%12, %6) : (i64, i64) -> i64
      %14 = "arith.trunci"(%13) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%14) : (i16) -> ()
    }) : (tensor<16208xi16>, tensor<16208xi16>, tensor<16208xi16>) -> tensor<16208xi16>
    "func.return"(%8) : (tensor<16208xi16>) -> ()
  }) : () -> ()
}) : () -> ()

