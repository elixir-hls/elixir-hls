#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0) -> (-d0 + 16143)>
#map3 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi8>) -> tensor<i8>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi8>):
    %0 = "arith.constant"() <{value = 0 : i8}> : () -> i8
    %1 = "tensor.empty"() : () -> tensor<i8>
    %2 = "linalg.generic"(%1) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg5: i8):
      "linalg.yield"(%0) : (i8) -> ()
    }) : (tensor<i8>) -> tensor<i8>
    %3 = "linalg.generic"(%arg1, %arg1, %2) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg2: i8, %arg3: i8, %arg4: i8):
      %4 = "arith.muli"(%arg2, %arg3) <{overflowFlags = #arith.overflow<none>}> : (i8, i8) -> i8
      %5 = "arith.addi"(%arg4, %4) <{overflowFlags = #arith.overflow<none>}> : (i8, i8) -> i8
      "linalg.yield"(%5) : (i8) -> ()
    }) : (tensor<16144xi8>, tensor<16144xi8>, tensor<i8>) -> tensor<i8>
    "func.return"(%3) : (tensor<i8>) -> ()
  }) : () -> ()
}) : () -> ()

