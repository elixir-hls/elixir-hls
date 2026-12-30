#map = affine_map<(d0) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi16>) -> tensor<16144xi16>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi16>):
    %0 = "arith.constant"() <{value = 5.000000e-01 : f32}> : () -> f32
    %1 = "tensor.empty"() : () -> tensor<16144xi16>
    %2 = "linalg.generic"(%arg1, %1) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg2: i16, %arg3: i16):
      %3 = "arith.sitofp"(%arg2) : (i16) -> f32
      %4 = "arith.mulf"(%3, %0) <{fastmath = #arith.fastmath<none>}> : (f32, f32) -> f32
      %5 = "arith.fptosi"(%4) : (f32) -> i16
      "linalg.yield"(%5) : (i16) -> ()
    }) : (tensor<16144xi16>, tensor<16144xi16>) -> tensor<16144xi16>
    "func.return"(%2) : (tensor<16144xi16>) -> ()
  }) : () -> ()
}) : () -> ()

