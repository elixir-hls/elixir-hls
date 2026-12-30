#map = affine_map<(d0, d1) -> (d0, d1)>
#map1 = affine_map<(d0, d1, d2) -> (d0, d1, d2)>
#map2 = affine_map<(d0, d1, d2) -> (0, d1, d2)>
#map3 = affine_map<(d0, d1, d2) -> (d0, d1)>
#map4 = affine_map<(d0) -> (d0)>
#map5 = affine_map<(d0, d1) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<1013x1019x32xi16>, tensor<1013x1019xi8>, tensor<32608xi16>) -> tensor<1013xi64>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<1013x1019x32xi16>, %arg2: tensor<1013x1019xi8>, %arg3: tensor<32608xi16>):
    %0 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %1 = "tensor.expand_shape"(%arg3) <{reassociation = [[0, 1, 2]], static_output_shape = array<i64: 1, 1019, 32>}> : (tensor<32608xi16>) -> tensor<1x1019x32xi16>
    %2 = "tensor.empty"() : () -> tensor<1013x1019xi64>
    %3 = "linalg.generic"(%2) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<1013x1019xi64>) -> tensor<1013x1019xi64>
    %4 = "linalg.generic"(%arg1, %1, %3) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg8: i16, %arg9: i16, %arg10: i64):
      %11 = "arith.extui"(%arg9) : (i16) -> i32
      %12 = "arith.extui"(%arg8) : (i16) -> i32
      %13 = "arith.muli"(%12, %11) <{overflowFlags = #arith.overflow<none>}> : (i32, i32) -> i32
      %14 = "arith.extsi"(%13) : (i32) -> i64
      %15 = "arith.addi"(%14, %arg10) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%15) : (i64) -> ()
    }) : (tensor<1013x1019x32xi16>, tensor<1x1019x32xi16>, tensor<1013x1019xi64>) -> tensor<1013x1019xi64>
    %5 = "tensor.empty"() : () -> tensor<1013xi64>
    %6 = "linalg.generic"(%5) <{indexing_maps = [#map4], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<1013xi64>) -> tensor<1013xi64>
    %7 = "linalg.generic"(%4, %arg2, %6) <{indexing_maps = [#map, #map, #map5], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg4: i64, %arg5: i8, %arg6: i64):
      %8 = "arith.extsi"(%arg5) : (i8) -> i64
      %9 = "arith.muli"(%arg4, %8) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %10 = "arith.addi"(%9, %arg6) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%10) : (i64) -> ()
    }) : (tensor<1013x1019xi64>, tensor<1013x1019xi8>, tensor<1013xi64>) -> tensor<1013xi64>
    "func.return"(%7) : (tensor<1013xi64>) -> ()
  }) : () -> ()
}) : () -> ()

