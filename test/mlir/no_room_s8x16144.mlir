#map = affine_map<(d0) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi8>) -> tensor<16144xi8>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi8>):
    %0 = "arith.constant"() <{value = 1 : i32}> : () -> i32
    %1 = "tensor.empty"() : () -> tensor<16144xi8>
    %2 = "linalg.generic"(%arg1, %1) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg2: i8, %arg3: i8):
      %3 = "arith.extsi"(%arg2) : (i8) -> i32
      %4 = "arith.addi"(%3, %0) <{overflowFlags = #arith.overflow<none>}> : (i32, i32) -> i32
      %5 = "arith.trunci"(%4) <{overflowFlags = #arith.overflow<none>}> : (i32) -> i8
      "linalg.yield"(%5) : (i8) -> ()
    }) : (tensor<16144xi8>, tensor<16144xi8>) -> tensor<16144xi8>
    "func.return"(%2) : (tensor<16144xi8>) -> ()
  }) : () -> ()
}) : () -> ()

