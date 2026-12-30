#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<(d0, d1, d2, d3) -> (d0, d1, d2, d3)>
#map2 = affine_map<(d0, d1, d2, d3) -> (d1, d3)>
#map3 = affine_map<(d0, d1, d2, d3) -> (d0, d2)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<2018x32416xi8>, tensor<32416xi16>) -> tensor<2018xi32>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<2018x32416xi8>, %arg2: tensor<32416xi16>):
    %0 = "arith.constant"() <{value = 0 : i32}> : () -> i32
    %1 = "tensor.empty"() : () -> tensor<2018xi32>
    %2 = "linalg.generic"(%1) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i32):
      "linalg.yield"(%0) : (i32) -> ()
    }) : (tensor<2018xi32>) -> tensor<2018xi32>
    %3 = "tensor.empty"() : () -> tensor<1009x1013x2x32xi8>
    %4 = "linalg.pack"(%arg1, %3) <{inner_dims_pos = array<i64: 0, 1>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 2, 32>}> : (tensor<2018x32416xi8>, tensor<1009x1013x2x32xi8>) -> tensor<1009x1013x2x32xi8>
    %5 = "tensor.empty"() : () -> tensor<1013x32xi16>
    %6 = "linalg.pack"(%arg2, %5) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 32>}> : (tensor<32416xi16>, tensor<1013x32xi16>) -> tensor<1013x32xi16>
    %7 = "tensor.empty"() : () -> tensor<1009x2xi32>
    %8 = "linalg.pack"(%2, %7) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 2>}> : (tensor<2018xi32>, tensor<1009x2xi32>) -> tensor<1009x2xi32>
    %9 = "linalg.generic"(%4, %6, %8) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg3: i8, %arg4: i16, %arg5: i32):
      %11 = "arith.extsi"(%arg3) : (i8) -> i32
      %12 = "arith.extsi"(%arg4) : (i16) -> i32
      %13 = "arith.muli"(%11, %12) <{overflowFlags = #arith.overflow<none>}> : (i32, i32) -> i32
      %14 = "arith.addi"(%arg5, %13) <{overflowFlags = #arith.overflow<none>}> : (i32, i32) -> i32
      "linalg.yield"(%14) : (i32) -> ()
    }) : (tensor<1009x1013x2x32xi8>, tensor<1013x32xi16>, tensor<1009x2xi32>) -> tensor<1009x2xi32>
    %10 = "linalg.unpack"(%9, %1) <{inner_dims_pos = array<i64: 0>, static_inner_tiles = array<i64: 2>}> : (tensor<1009x2xi32>, tensor<2018xi32>) -> tensor<2018xi32>
    "func.return"(%10) : (tensor<2018xi32>) -> ()
  }) : () -> ()
}) : () -> ()

