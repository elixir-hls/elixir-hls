#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<() -> ()>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi16>, tensor<16144xi16>) -> (tensor<i64>, tensor<16144xi64>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi16>, %arg2: tensor<16144xi16>):
    %0 = "arith.constant"() <{value = -9223372036854775808 : i64}> : () -> i64
    %1 = "tensor.empty"() : () -> tensor<16144xi64>
    %2 = "linalg.generic"(%arg1, %arg2, %1) <{indexing_maps = [#map, #map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg6: i16, %arg7: i16, %arg8: i64):
      %7 = "arith.extsi"(%arg7) : (i16) -> i64
      %8 = "arith.extsi"(%arg6) : (i16) -> i64
      %9 = "arith.addi"(%8, %7) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%9) : (i64) -> ()
    }) : (tensor<16144xi16>, tensor<16144xi16>, tensor<16144xi64>) -> tensor<16144xi64>
    %3 = "tensor.empty"() : () -> tensor<i64>
    %4 = "linalg.generic"(%3) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg5: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %5 = "linalg.generic"(%2, %4) <{indexing_maps = [#map, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg3: i64, %arg4: i64):
      %6 = "arith.maxsi"(%arg3, %arg4) : (i64, i64) -> i64
      "linalg.yield"(%6) : (i64) -> ()
    }) : (tensor<16144xi64>, tensor<i64>) -> tensor<i64>
    "func.return"(%5, %2) : (tensor<i64>, tensor<16144xi64>) -> ()
  }) : () -> ()
}) : () -> ()

