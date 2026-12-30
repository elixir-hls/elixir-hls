#map = affine_map<(d0) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi8>) -> tensor<16208xi16>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi8>):
    %0 = "tensor.empty"() : () -> tensor<16208xi16>
    %1 = "linalg.generic"(%arg1, %0) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg2: i8, %arg3: i16):
      %2 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %3 = "arith.index_cast"(%2) : (index) -> i16
      %4 = "arith.extsi"(%arg2) : (i8) -> i16
      %5 = "arith.addi"(%4, %3) <{overflowFlags = #arith.overflow<none>}> : (i16, i16) -> i16
      "linalg.yield"(%5) : (i16) -> ()
    }) : (tensor<16208xi8>, tensor<16208xi16>) -> tensor<16208xi16>
    "func.return"(%1) : (tensor<16208xi16>) -> ()
  }) : () -> ()
}) : () -> ()

