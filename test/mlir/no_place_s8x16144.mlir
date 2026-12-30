#map = affine_map<(d0) -> (-d0 + 16143)>
#map1 = affine_map<(d0) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi8>) -> tensor<16144xi8>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi8>):
    %0 = "tensor.empty"() : () -> tensor<16144xi8>
    %1 = "linalg.generic"(%arg1, %0) <{indexing_maps = [#map, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg2: i8, %arg3: i8):
      "linalg.yield"(%arg2) : (i8) -> ()
    }) : (tensor<16144xi8>, tensor<16144xi8>) -> tensor<16144xi8>
    "func.return"(%1) : (tensor<16144xi8>) -> ()
  }) : () -> ()
}) : () -> ()

