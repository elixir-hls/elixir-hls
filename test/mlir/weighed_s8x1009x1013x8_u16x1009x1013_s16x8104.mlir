#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<(d0, d1, d2) -> (d0, d1, d2)>
#map2 = affine_map<(d0, d1, d2) -> (d0, d1, 0)>
#map3 = affine_map<(d0, d1, d2) -> (d1, d2)>
#map4 = affine_map<(d0, d1, d2) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<1009x1013x8xi8>, tensor<1009x1013xi16>, tensor<8104xi16>) -> tensor<1009xi64>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<1009x1013x8xi8>, %arg2: tensor<1009x1013xi16>, %arg3: tensor<8104xi16>):
    %0 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %1 = "tensor.expand_shape"(%arg2) <{reassociation = [[0], [1, 2]], static_output_shape = array<i64: 1009, 1013, 1>}> : (tensor<1009x1013xi16>) -> tensor<1009x1013x1xi16>
    %2 = "tensor.expand_shape"(%arg3) <{reassociation = [[0, 1]], static_output_shape = array<i64: 1013, 8>}> : (tensor<8104xi16>) -> tensor<1013x8xi16>
    %3 = "tensor.empty"() : () -> tensor<1009xi64>
    %4 = "linalg.generic"(%3) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<1009xi64>) -> tensor<1009xi64>
    %5 = "linalg.generic"(%arg1, %1, %2, %4) <{indexing_maps = [#map1, #map2, #map3, #map4], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 3, 1>}> ({
    ^bb0(%arg4: i8, %arg5: i16, %arg6: i16, %arg7: i64):
      %6 = "arith.extsi"(%arg6) : (i16) -> i64
      %7 = "arith.extui"(%arg5) : (i16) -> i64
      %8 = "arith.extsi"(%arg4) : (i8) -> i64
      %9 = "arith.muli"(%8, %7) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %10 = "arith.muli"(%9, %6) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %11 = "arith.addi"(%10, %arg7) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%11) : (i64) -> ()
    }) : (tensor<1009x1013x8xi8>, tensor<1009x1013x1xi16>, tensor<1013x8xi16>, tensor<1009xi64>) -> tensor<1009xi64>
    "func.return"(%5) : (tensor<1009xi64>) -> ()
  }) : () -> ()
}) : () -> ()

