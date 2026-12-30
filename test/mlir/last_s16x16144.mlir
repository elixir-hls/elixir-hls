#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<() -> ()>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi16>) -> (tensor<i32>, tensor<i64>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi16>):
    %0 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = 0 : i32}> : () -> i32
    %2 = "arith.constant"() <{value = -32768 : i16}> : () -> i16
    %3 = "tensor.empty"() : () -> tensor<16144xi32>
    %4 = "linalg.generic"(%3) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i32):
      %24 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %25 = "arith.index_cast"(%24) : (index) -> i32
      "linalg.yield"(%25) : (i32) -> ()
    }) : (tensor<16144xi32>) -> tensor<16144xi32>
    %5 = "tensor.empty"() : () -> tensor<i16>
    %6 = "linalg.generic"(%5) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i16):
      "linalg.yield"(%2) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %7 = "tensor.empty"() : () -> tensor<i32>
    %8 = "linalg.generic"(%7) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i32):
      "linalg.yield"(%1) : (i32) -> ()
    }) : (tensor<i32>) -> tensor<i32>
    %9:2 = "linalg.generic"(%arg1, %4, %6, %8) <{indexing_maps = [#map, #map, #map2, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 2>}> ({
    ^bb0(%arg6: i16, %arg7: i32, %arg8: i16, %arg9: i32):
      %17 = "arith.cmpi"(%arg8, %arg6) <{predicate = 4 : i64}> : (i16, i16) -> i1
      %18 = "arith.maxsi"(%arg8, %arg6) : (i16, i16) -> i16
      %19 = "arith.cmpi"(%arg8, %arg6) <{predicate = 0 : i64}> : (i16, i16) -> i1
      %20 = "arith.cmpi"(%arg9, %arg7) <{predicate = 4 : i64}> : (i32, i32) -> i1
      %21 = "arith.andi"(%19, %20) : (i1, i1) -> i1
      %22 = "arith.ori"(%17, %21) : (i1, i1) -> i1
      %23 = "arith.select"(%22, %arg9, %arg7) : (i1, i32, i32) -> i32
      "linalg.yield"(%18, %23) : (i16, i32) -> ()
    }) : (tensor<16144xi16>, tensor<16144xi32>, tensor<i16>, tensor<i32>) -> (tensor<i16>, tensor<i32>)
    %10 = "tensor.empty"() : () -> tensor<i64>
    %11 = "linalg.generic"(%10) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg5: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %12 = "linalg.generic"(%arg1, %4, %11) <{indexing_maps = [#map, #map, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg2: i16, %arg3: i32, %arg4: i64):
      %13 = "arith.extsi"(%arg3) : (i32) -> i64
      %14 = "arith.extsi"(%arg2) : (i16) -> i64
      %15 = "arith.muli"(%14, %13) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %16 = "arith.addi"(%15, %arg4) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%16) : (i64) -> ()
    }) : (tensor<16144xi16>, tensor<16144xi32>, tensor<i64>) -> tensor<i64>
    "func.return"(%9#1, %12) : (tensor<i32>, tensor<i64>) -> ()
  }) : () -> ()
}) : () -> ()

