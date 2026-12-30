#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<() -> ()>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>) -> (tensor<i64>, tensor<i64>, tensor<i32>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>):
    %0 = "arith.constant"() <{value = 4 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = 100 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 0 : i32}> : () -> i32
    %3 = "arith.constant"() <{value = -9223372036854775808 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %5 = "tensor.empty"() : () -> tensor<16208xi64>
    %6 = "linalg.generic"(%arg1, %5) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg17: i16, %arg18: i64):
      %46 = "arith.extsi"(%arg17) : (i16) -> i64
      "linalg.yield"(%46) : (i64) -> ()
    }) : (tensor<16208xi16>, tensor<16208xi64>) -> tensor<16208xi64>
    %7 = "tensor.empty"() : () -> tensor<i64>
    %8 = "linalg.generic"(%7) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg16: i64):
      "linalg.yield"(%4) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %9 = "linalg.generic"(%6, %8) <{indexing_maps = [#map, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg14: i64, %arg15: i64):
      %41 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %42 = "arith.index_cast"(%41) : (index) -> i8
      %43 = "arith.extsi"(%42) : (i8) -> i64
      %44 = "arith.muli"(%arg14, %43) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %45 = "arith.addi"(%44, %arg15) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%45) : (i64) -> ()
    }) : (tensor<16208xi64>, tensor<i64>) -> tensor<i64>
    %10 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i64):
      %39 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %40 = "arith.index_cast"(%39) : (index) -> i64
      "linalg.yield"(%40) : (i64) -> ()
    }) : (tensor<16208xi64>) -> tensor<16208xi64>
    %11 = "linalg.generic"(%7) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %12 = "linalg.generic"(%6, %10, %8) <{indexing_maps = [#map, #map, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg9: i64, %arg10: i64, %arg11: i64):
      %30 = "arith.trunci"(%arg10) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i32
      %31 = "arith.extsi"(%30) : (i32) -> i64
      %32 = "tensor.extract"(%11) : (tensor<i64>) -> i64
      %33 = "arith.addi"(%32, %arg10) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %34 = "arith.trunci"(%33) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i8
      %35 = "arith.extsi"(%34) : (i8) -> i64
      %36 = "arith.muli"(%arg9, %35) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %37 = "arith.addi"(%36, %31) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %38 = "arith.addi"(%37, %arg11) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%38) : (i64) -> ()
    }) : (tensor<16208xi64>, tensor<16208xi64>, tensor<i64>) -> tensor<i64>
    %13 = "linalg.generic"(%7) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %14 = "linalg.generic"(%7) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i64):
      "linalg.yield"(%3) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %15 = "tensor.empty"() : () -> tensor<i32>
    %16 = "linalg.generic"(%15) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i32):
      "linalg.yield"(%2) : (i32) -> ()
    }) : (tensor<i32>) -> tensor<i32>
    %17:2 = "linalg.generic"(%6, %10, %14, %16) <{indexing_maps = [#map, #map, #map2, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 2>}> ({
    ^bb0(%arg2: i64, %arg3: i64, %arg4: i64, %arg5: i32):
      %18 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %19 = "arith.index_cast"(%18) : (index) -> i32
      %20 = "tensor.extract"(%13) : (tensor<i64>) -> i64
      %21 = "arith.muli"(%20, %arg2) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %22 = "arith.addi"(%21, %arg3) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %23 = "arith.cmpi"(%arg4, %22) <{predicate = 4 : i64}> : (i64, i64) -> i1
      %24 = "arith.maxsi"(%arg4, %22) : (i64, i64) -> i64
      %25 = "arith.cmpi"(%arg4, %22) <{predicate = 0 : i64}> : (i64, i64) -> i1
      %26 = "arith.cmpi"(%arg5, %19) <{predicate = 2 : i64}> : (i32, i32) -> i1
      %27 = "arith.andi"(%25, %26) : (i1, i1) -> i1
      %28 = "arith.ori"(%23, %27) : (i1, i1) -> i1
      %29 = "arith.select"(%28, %arg5, %19) : (i1, i32, i32) -> i32
      "linalg.yield"(%24, %29) : (i64, i32) -> ()
    }) : (tensor<16208xi64>, tensor<16208xi64>, tensor<i64>, tensor<i32>) -> (tensor<i64>, tensor<i32>)
    "func.return"(%9, %12, %17#1) : (tensor<i64>, tensor<i64>, tensor<i32>) -> ()
  }) : () -> ()
}) : () -> ()

