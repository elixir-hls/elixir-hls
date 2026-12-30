#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<(d0, d1, d2, d3) -> (d0, d1, d2, d3)>
#map2 = affine_map<(d0, d1, d2, d3) -> (d1, d3)>
#map3 = affine_map<(d0, d1, d2, d3) -> (d0, d2)>
#map4 = affine_map<() -> ()>
#map5 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<1013x32608xi8>, tensor<32608xi16>) -> tensor<1013xi64>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<1013x32608xi8>, %arg2: tensor<32608xi16>):
    %0 = "arith.constant"() <{value = -32768 : i16}> : () -> i16
    %1 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %2 = "tensor.empty"() : () -> tensor<1013xi64>
    %3 = "linalg.generic"(%2) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<1013xi64>) -> tensor<1013xi64>
    %4 = "tensor.empty"() : () -> tensor<1013x1019x1x32xi8>
    %5 = "linalg.pack"(%arg1, %4) <{inner_dims_pos = array<i64: 0, 1>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 1, 32>}> : (tensor<1013x32608xi8>, tensor<1013x1019x1x32xi8>) -> tensor<1013x1019x1x32xi8>
    %6 = "tensor.empty"() : () -> tensor<1019x32xi16>
    %7 = "linalg.pack"(%arg2, %6) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 32>}> : (tensor<32608xi16>, tensor<1019x32xi16>) -> tensor<1019x32xi16>
    %8 = "tensor.empty"() : () -> tensor<1013x1xi64>
    %9 = "linalg.pack"(%3, %8) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 1>}> : (tensor<1013xi64>, tensor<1013x1xi64>) -> tensor<1013x1xi64>
    %10 = "linalg.generic"(%5, %7, %9) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg9: i8, %arg10: i16, %arg11: i64):
      %23 = "arith.extsi"(%arg9) : (i8) -> i64
      %24 = "arith.extsi"(%arg10) : (i16) -> i64
      %25 = "arith.muli"(%23, %24) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %26 = "arith.addi"(%arg11, %25) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%26) : (i64) -> ()
    }) : (tensor<1013x1019x1x32xi8>, tensor<1019x32xi16>, tensor<1013x1xi64>) -> tensor<1013x1xi64>
    %11 = "linalg.unpack"(%10, %2) <{inner_dims_pos = array<i64: 0>, static_inner_tiles = array<i64: 1>}> : (tensor<1013x1xi64>, tensor<1013xi64>) -> tensor<1013xi64>
    %12 = "tensor.empty"() : () -> tensor<i16>
    %13 = "linalg.generic"(%12) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i16):
      "linalg.yield"(%0) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %14 = "linalg.generic"(%arg2, %13) <{indexing_maps = [#map, #map5], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg6: i16, %arg7: i16):
      %22 = "arith.maxsi"(%arg6, %arg7) : (i16, i16) -> i16
      "linalg.yield"(%22) : (i16) -> ()
    }) : (tensor<32608xi16>, tensor<i16>) -> tensor<i16>
    %15 = "tensor.empty"() : () -> tensor<i64>
    %16 = "linalg.generic"(%15) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg5: i64):
      %20 = "tensor.extract"(%14) : (tensor<i16>) -> i16
      %21 = "arith.extsi"(%20) : (i16) -> i64
      "linalg.yield"(%21) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %17 = "linalg.generic"(%11, %2) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg3: i64, %arg4: i64):
      %18 = "tensor.extract"(%16) : (tensor<i64>) -> i64
      %19 = "arith.addi"(%arg3, %18) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%19) : (i64) -> ()
    }) : (tensor<1013xi64>, tensor<1013xi64>) -> tensor<1013xi64>
    "func.return"(%17) : (tensor<1013xi64>) -> ()
  }) : () -> ()
}) : () -> ()

