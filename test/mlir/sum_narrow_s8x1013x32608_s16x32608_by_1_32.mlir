#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<(d0, d1, d2, d3) -> (d0, d1, d2, d3)>
#map2 = affine_map<(d0, d1, d2, d3) -> (d1, d3)>
#map3 = affine_map<(d0, d1, d2, d3) -> (d0, d2)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<1013x32608xi8>, tensor<32608xi16>) -> tensor<1013xi32>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<1013x32608xi8>, %arg2: tensor<32608xi16>):
    %0 = "arith.constant"() <{value = 8 : i32}> : () -> i32
    %1 = "arith.constant"() <{value = 0 : i32}> : () -> i32
    %2 = "tensor.empty"() : () -> tensor<1013xi32>
    %3 = "linalg.generic"(%2) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i32):
      "linalg.yield"(%1) : (i32) -> ()
    }) : (tensor<1013xi32>) -> tensor<1013xi32>
    %4 = "tensor.empty"() : () -> tensor<1013x1019x1x32xi8>
    %5 = "linalg.pack"(%arg1, %4) <{inner_dims_pos = array<i64: 0, 1>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 1, 32>}> : (tensor<1013x32608xi8>, tensor<1013x1019x1x32xi8>) -> tensor<1013x1019x1x32xi8>
    %6 = "tensor.empty"() : () -> tensor<1019x32xi16>
    %7 = "linalg.pack"(%arg2, %6) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 32>}> : (tensor<32608xi16>, tensor<1019x32xi16>) -> tensor<1019x32xi16>
    %8 = "tensor.empty"() : () -> tensor<1013x1xi32>
    %9 = "linalg.pack"(%3, %8) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 1>}> : (tensor<1013xi32>, tensor<1013x1xi32>) -> tensor<1013x1xi32>
    %10 = "linalg.generic"(%5, %7, %9) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg5: i8, %arg6: i16, %arg7: i32):
      %14 = "arith.extsi"(%arg5) : (i8) -> i32
      %15 = "arith.extsi"(%arg6) : (i16) -> i32
      %16 = "arith.muli"(%14, %15) <{overflowFlags = #arith.overflow<none>}> : (i32, i32) -> i32
      %17 = "arith.addi"(%arg7, %16) <{overflowFlags = #arith.overflow<none>}> : (i32, i32) -> i32
      "linalg.yield"(%17) : (i32) -> ()
    }) : (tensor<1013x1019x1x32xi8>, tensor<1019x32xi16>, tensor<1013x1xi32>) -> tensor<1013x1xi32>
    %11 = "linalg.unpack"(%10, %2) <{inner_dims_pos = array<i64: 0>, static_inner_tiles = array<i64: 1>}> : (tensor<1013x1xi32>, tensor<1013xi32>) -> tensor<1013xi32>
    %12 = "linalg.generic"(%11, %2) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg3: i32, %arg4: i32):
      %13 = "arith.shrsi"(%arg3, %0) : (i32, i32) -> i32
      "linalg.yield"(%13) : (i32) -> ()
    }) : (tensor<1013xi32>, tensor<1013xi32>) -> tensor<1013xi32>
    "func.return"(%12) : (tensor<1013xi32>) -> ()
  }) : () -> ()
}) : () -> ()

