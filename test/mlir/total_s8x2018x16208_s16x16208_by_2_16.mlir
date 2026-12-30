#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<(d0, d1, d2, d3) -> (d0, d1, d2, d3)>
#map2 = affine_map<(d0, d1, d2, d3) -> (d1, d3)>
#map3 = affine_map<(d0, d1, d2, d3) -> (d0, d2)>
#map4 = affine_map<() -> ()>
#map5 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<2018x16208xi8>, tensor<16208xi16>) -> tensor<i64>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<2018x16208xi8>, %arg2: tensor<16208xi16>):
    %0 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %1 = "tensor.empty"() : () -> tensor<2018xi64>
    %2 = "linalg.generic"(%1) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<2018xi64>) -> tensor<2018xi64>
    %3 = "tensor.empty"() : () -> tensor<1009x1013x2x16xi8>
    %4 = "linalg.pack"(%arg1, %3) <{inner_dims_pos = array<i64: 0, 1>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 2, 16>}> : (tensor<2018x16208xi8>, tensor<1009x1013x2x16xi8>) -> tensor<1009x1013x2x16xi8>
    %5 = "tensor.empty"() : () -> tensor<1013x16xi16>
    %6 = "linalg.pack"(%arg2, %5) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 16>}> : (tensor<16208xi16>, tensor<1013x16xi16>) -> tensor<1013x16xi16>
    %7 = "tensor.empty"() : () -> tensor<1009x2xi64>
    %8 = "linalg.pack"(%2, %7) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 2>}> : (tensor<2018xi64>, tensor<1009x2xi64>) -> tensor<1009x2xi64>
    %9 = "linalg.generic"(%4, %6, %8) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg6: i8, %arg7: i16, %arg8: i64):
      %15 = "arith.extsi"(%arg6) : (i8) -> i64
      %16 = "arith.extsi"(%arg7) : (i16) -> i64
      %17 = "arith.muli"(%15, %16) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %18 = "arith.addi"(%arg8, %17) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%18) : (i64) -> ()
    }) : (tensor<1009x1013x2x16xi8>, tensor<1013x16xi16>, tensor<1009x2xi64>) -> tensor<1009x2xi64>
    %10 = "linalg.unpack"(%9, %1) <{inner_dims_pos = array<i64: 0>, static_inner_tiles = array<i64: 2>}> : (tensor<1009x2xi64>, tensor<2018xi64>) -> tensor<2018xi64>
    %11 = "tensor.empty"() : () -> tensor<i64>
    %12 = "linalg.generic"(%11) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg5: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %13 = "linalg.generic"(%10, %12) <{indexing_maps = [#map, #map5], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg3: i64, %arg4: i64):
      %14 = "arith.addi"(%arg3, %arg4) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%14) : (i64) -> ()
    }) : (tensor<2018xi64>, tensor<i64>) -> tensor<i64>
    "func.return"(%13) : (tensor<i64>) -> ()
  }) : () -> ()
}) : () -> ()

