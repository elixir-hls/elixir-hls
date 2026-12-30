#map = affine_map<(d0, d1) -> (d0, d1)>
#map1 = affine_map<(d0, d1, d2) -> (d0, d1, d2)>
#map2 = affine_map<(d0, d1, d2) -> (0, d1, d2)>
#map3 = affine_map<(d0, d1, d2) -> (d0, d1)>
#map4 = affine_map<(d0) -> (d0)>
#map5 = affine_map<(d0, d1) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<1009x1013x32xi8>, tensor<1009x1013xi16>, tensor<32416xi16>) -> tensor<1009xi64>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<1009x1013x32xi8>, %arg2: tensor<1009x1013xi16>, %arg3: tensor<32416xi16>):
    %0 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %1 = "tensor.expand_shape"(%arg3) <{reassociation = [[0, 1, 2]], static_output_shape = array<i64: 1, 1013, 32>}> : (tensor<32416xi16>) -> tensor<1x1013x32xi16>
    %2 = "tensor.empty"() : () -> tensor<1009x1013xi64>
    %3 = "linalg.generic"(%2) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg18: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<1009x1013xi64>) -> tensor<1009x1013xi64>
    %4 = "linalg.generic"(%arg1, %1, %3) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg15: i8, %arg16: i16, %arg17: i64):
      %16 = "arith.extsi"(%arg16) : (i16) -> i64
      %17 = "arith.extsi"(%arg15) : (i8) -> i64
      %18 = "arith.muli"(%17, %16) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %19 = "arith.addi"(%18, %arg17) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%19) : (i64) -> ()
    }) : (tensor<1009x1013x32xi8>, tensor<1x1013x32xi16>, tensor<1009x1013xi64>) -> tensor<1009x1013xi64>
    %5 = "linalg.generic"(%arg2, %2) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg13: i16, %arg14: i64):
      %15 = "arith.extsi"(%arg13) : (i16) -> i64
      "linalg.yield"(%15) : (i64) -> ()
    }) : (tensor<1009x1013xi16>, tensor<1009x1013xi64>) -> tensor<1009x1013xi64>
    %6 = "tensor.empty"() : () -> tensor<1009xi64>
    %7 = "linalg.generic"(%6) <{indexing_maps = [#map4], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<1009xi64>) -> tensor<1009xi64>
    %8 = "linalg.generic"(%4, %5, %7) <{indexing_maps = [#map, #map, #map5], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg9: i64, %arg10: i64, %arg11: i64):
      %13 = "arith.muli"(%arg9, %arg10) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %14 = "arith.addi"(%13, %arg11) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%14) : (i64) -> ()
    }) : (tensor<1009x1013xi64>, tensor<1009x1013xi64>, tensor<1009xi64>) -> tensor<1009xi64>
    %9 = "linalg.generic"(%5, %7) <{indexing_maps = [#map, #map5], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg7: i64, %arg8: i64):
      %12 = "arith.addi"(%arg7, %arg8) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%12) : (i64) -> ()
    }) : (tensor<1009x1013xi64>, tensor<1009xi64>) -> tensor<1009xi64>
    %10 = "linalg.generic"(%8, %9, %6) <{indexing_maps = [#map4, #map4, #map4], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg4: i64, %arg5: i64, %arg6: i64):
      %11 = "arith.addi"(%arg4, %arg5) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%11) : (i64) -> ()
    }) : (tensor<1009xi64>, tensor<1009xi64>, tensor<1009xi64>) -> tensor<1009xi64>
    "func.return"(%10) : (tensor<1009xi64>) -> ()
  }) : () -> ()
}) : () -> ()

