#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>) -> (tensor<i16>, tensor<i16>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>):
    %0 = "arith.constant"() <{value = -32768 : i16}> : () -> i16
    %1 = "arith.constant"() <{value = 32767 : i16}> : () -> i16
    %2 = "tensor.empty"() : () -> tensor<i16>
    %3 = "linalg.generic"(%2) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i16):
      "linalg.yield"(%1) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %4 = "linalg.generic"(%arg1, %3) <{indexing_maps = [#map1, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg5: i16, %arg6: i16):
      %8 = "arith.minsi"(%arg5, %arg6) : (i16, i16) -> i16
      "linalg.yield"(%8) : (i16) -> ()
    }) : (tensor<16208xi16>, tensor<i16>) -> tensor<i16>
    %5 = "linalg.generic"(%2) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg4: i16):
      "linalg.yield"(%0) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %6 = "linalg.generic"(%arg1, %5) <{indexing_maps = [#map1, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg2: i16, %arg3: i16):
      %7 = "arith.maxsi"(%arg2, %arg3) : (i16, i16) -> i16
      "linalg.yield"(%7) : (i16) -> ()
    }) : (tensor<16208xi16>, tensor<i16>) -> tensor<i16>
    "func.return"(%4, %6) : (tensor<i16>, tensor<i16>) -> ()
  }) : () -> ()
}) : () -> ()

