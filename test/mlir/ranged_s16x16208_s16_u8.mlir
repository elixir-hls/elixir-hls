#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>, tensor<i16>, tensor<i8>) -> (tensor<i32>, tensor<i16>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>, %arg2: tensor<i16>, %arg3: tensor<i8>):
    %0 = "arith.constant"() <{value = 32767 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = -32768 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = -32768 : i16}> : () -> i16
    %3 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %5 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %6 = "tensor.empty"() : () -> tensor<i64>
    %7 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg19: i64):
      "linalg.yield"(%5) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %8 = "linalg.generic"(%arg1, %7) <{indexing_maps = [#map1, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg17: i16, %arg18: i64):
      %47 = "arith.extsi"(%arg17) : (i16) -> i64
      %48 = "arith.addi"(%47, %arg18) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%48) : (i64) -> ()
    }) : (tensor<16208xi16>, tensor<i64>) -> tensor<i64>
    %9 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg16: i64):
      %45 = "tensor.extract"(%arg3) : (tensor<i8>) -> i8
      %46 = "arith.extui"(%45) : (i8) -> i64
      "linalg.yield"(%46) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %10 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg15: i64):
      %40 = "tensor.extract"(%9) : (tensor<i64>) -> i64
      %41 = "tensor.extract"(%8) : (tensor<i64>) -> i64
      %42 = "arith.cmpi"(%40, %3) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %43 = "arith.select"(%42, %40, %4) : (i1, i64, i64) -> i64
      %44 = "arith.shrsi"(%41, %43) : (i64, i64) -> i64
      "linalg.yield"(%44) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %11 = "tensor.empty"() : () -> tensor<i32>
    %12 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg14: i32):
      %38 = "tensor.extract"(%10) : (tensor<i64>) -> i64
      %39 = "arith.trunci"(%38) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i32
      "linalg.yield"(%39) : (i32) -> ()
    }) : (tensor<i32>) -> tensor<i32>
    %13 = "tensor.empty"() : () -> tensor<i16>
    %14 = "linalg.generic"(%13) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i16):
      "linalg.yield"(%2) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %15 = "linalg.generic"(%arg1, %14) <{indexing_maps = [#map1, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg11: i16, %arg12: i16):
      %37 = "arith.maxsi"(%arg11, %arg12) : (i16, i16) -> i16
      "linalg.yield"(%37) : (i16) -> ()
    }) : (tensor<16208xi16>, tensor<i16>) -> tensor<i16>
    %16 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i64):
      %35 = "tensor.extract"(%15) : (tensor<i16>) -> i16
      %36 = "arith.extsi"(%35) : (i16) -> i64
      "linalg.yield"(%36) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %17 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i64):
      %33 = "tensor.extract"(%arg2) : (tensor<i16>) -> i16
      %34 = "arith.extsi"(%33) : (i16) -> i64
      "linalg.yield"(%34) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %18 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i64):
      %30 = "tensor.extract"(%17) : (tensor<i64>) -> i64
      %31 = "tensor.extract"(%16) : (tensor<i64>) -> i64
      %32 = "arith.addi"(%31, %30) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%32) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %19 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %20 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %21 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg5: i64):
      %25 = "tensor.extract"(%20) : (tensor<i64>) -> i64
      %26 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %27 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %28 = "arith.maxsi"(%27, %26) : (i64, i64) -> i64
      %29 = "arith.minsi"(%28, %25) : (i64, i64) -> i64
      "linalg.yield"(%29) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %22 = "linalg.generic"(%13) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg4: i16):
      %23 = "tensor.extract"(%21) : (tensor<i64>) -> i64
      %24 = "arith.trunci"(%23) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%24) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    "func.return"(%12, %22) : (tensor<i32>, tensor<i16>) -> ()
  }) : () -> ()
}) : () -> ()

