#map = affine_map<(d0) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi8>) -> tensor<16144xi8>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi8>):
    %0 = "tensor.extract_slice"(%arg1) <{operandSegmentSizes = array<i32: 1, 0, 0, 0>, static_offsets = array<i64: 0>, static_sizes = array<i64: 1>, static_strides = array<i64: 1>}> : (tensor<16144xi8>) -> tensor<1xi8>
    %1 = "tensor.collapse_shape"(%0) <{reassociation = []}> : (tensor<1xi8>) -> tensor<i8>
    %2 = "tensor.empty"() : () -> tensor<16144xi8>
    %3 = "linalg.generic"(%arg1, %2) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg2: i8, %arg3: i8):
      %4 = "tensor.extract"(%1) : (tensor<i8>) -> i8
      %5 = "arith.addi"(%arg2, %4) <{overflowFlags = #arith.overflow<none>}> : (i8, i8) -> i8
      "linalg.yield"(%5) : (i8) -> ()
    }) : (tensor<16144xi8>, tensor<16144xi8>) -> tensor<16144xi8>
    "func.return"(%3) : (tensor<16144xi8>) -> ()
  }) : () -> ()
}) : () -> ()

