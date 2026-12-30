#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>, tensor<i16>) -> (tensor<16208xi64>, tensor<i32>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>, %arg2: tensor<i16>):
    %0 = "arith.constant"() <{value = 0 : i32}> : () -> i32
    %1 = "arith.constant"() <{value = -32768 : i16}> : () -> i16
    %2 = "tensor.empty"() : () -> tensor<16208xi64>
    %3 = "tensor.empty"() : () -> tensor<i64>
    %4 = "linalg.generic"(%3) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i64):
      %23 = "tensor.extract"(%arg2) : (tensor<i16>) -> i16
      %24 = "arith.extsi"(%23) : (i16) -> i64
      "linalg.yield"(%24) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %5 = "linalg.generic"(%arg1, %2) <{indexing_maps = [#map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg8: i16, %arg9: i64):
      %20 = "tensor.extract"(%4) : (tensor<i64>) -> i64
      %21 = "arith.extsi"(%arg8) : (i16) -> i64
      %22 = "arith.addi"(%21, %20) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%22) : (i64) -> ()
    }) : (tensor<16208xi16>, tensor<16208xi64>) -> tensor<16208xi64>
    %6 = "tensor.empty"() : () -> tensor<i16>
    %7 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i16):
      "linalg.yield"(%1) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %8 = "tensor.empty"() : () -> tensor<i32>
    %9 = "linalg.generic"(%8) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i32):
      "linalg.yield"(%0) : (i32) -> ()
    }) : (tensor<i32>) -> tensor<i32>
    %10:2 = "linalg.generic"(%arg1, %7, %9) <{indexing_maps = [#map1, #map2, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 2>}> ({
    ^bb0(%arg3: i16, %arg4: i16, %arg5: i32):
      %11 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %12 = "arith.index_cast"(%11) : (index) -> i32
      %13 = "arith.cmpi"(%arg4, %arg3) <{predicate = 4 : i64}> : (i16, i16) -> i1
      %14 = "arith.maxsi"(%arg4, %arg3) : (i16, i16) -> i16
      %15 = "arith.cmpi"(%arg4, %arg3) <{predicate = 0 : i64}> : (i16, i16) -> i1
      %16 = "arith.cmpi"(%arg5, %12) <{predicate = 2 : i64}> : (i32, i32) -> i1
      %17 = "arith.andi"(%15, %16) : (i1, i1) -> i1
      %18 = "arith.ori"(%13, %17) : (i1, i1) -> i1
      %19 = "arith.select"(%18, %arg5, %12) : (i1, i32, i32) -> i32
      "linalg.yield"(%14, %19) : (i16, i32) -> ()
    }) : (tensor<16208xi16>, tensor<i16>, tensor<i32>) -> (tensor<i16>, tensor<i32>)
    "func.return"(%5, %10#1) : (tensor<16208xi64>, tensor<i32>) -> ()
  }) : () -> ()
}) : () -> ()

