#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<() -> ()>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>) -> tensor<16208xi64>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>):
    %0 = "arith.constant"() <{value = 9223372036854775807 : i64}> : () -> i64
    %1 = "tensor.empty"() : () -> tensor<16208xi64>
    %2 = "linalg.generic"(%arg1, %1) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg7: i16, %arg8: i64):
      %10 = "arith.extsi"(%arg7) : (i16) -> i64
      "linalg.yield"(%10) : (i64) -> ()
    }) : (tensor<16208xi16>, tensor<16208xi64>) -> tensor<16208xi64>
    %3 = "tensor.empty"() : () -> tensor<i64>
    %4 = "linalg.generic"(%3) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %5 = "linalg.generic"(%2, %4) <{indexing_maps = [#map, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg4: i64, %arg5: i64):
      %9 = "arith.minsi"(%arg4, %arg5) : (i64, i64) -> i64
      "linalg.yield"(%9) : (i64) -> ()
    }) : (tensor<16208xi64>, tensor<i64>) -> tensor<i64>
    %6 = "linalg.generic"(%2, %1) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg2: i64, %arg3: i64):
      %7 = "tensor.extract"(%5) : (tensor<i64>) -> i64
      %8 = "arith.subi"(%arg2, %7) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%8) : (i64) -> ()
    }) : (tensor<16208xi64>, tensor<16208xi64>) -> tensor<16208xi64>
    "func.return"(%6) : (tensor<16208xi64>) -> ()
  }) : () -> ()
}) : () -> ()

