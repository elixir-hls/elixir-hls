#map = affine_map<() -> ()>
#map1 = affine_map<(d0, d1) -> (d0, d1)>
#map2 = affine_map<(d0, d1, d2) -> (d0, d1, d2)>
#map3 = affine_map<(d0, d1, d2) -> (0, d1, d2)>
#map4 = affine_map<(d0, d1, d2) -> (d0, d1)>
#map5 = affine_map<(d0) -> (d0)>
#map6 = affine_map<(d0, d1) -> (d0)>
#map7 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<1013x1019x8xi8>, tensor<1013x1019xi16>, tensor<8152xi16>, tensor<i16>, tensor<i16>) -> (tensor<i16>, tensor<1013xi16>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<1013x1019x8xi8>, %arg2: tensor<1013x1019xi16>, %arg3: tensor<8152xi16>, %arg4: tensor<i16>, %arg5: tensor<i16>):
    %0 = "arith.constant"() <{value = 15 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = -9223372036854775808 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %5 = "tensor.empty"() : () -> tensor<i64>
    %6 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg30: i64):
      %67 = "tensor.extract"(%arg5) : (tensor<i16>) -> i16
      %68 = "arith.extsi"(%67) : (i16) -> i64
      "linalg.yield"(%68) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %7 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg29: i64):
      %65 = "tensor.extract"(%arg4) : (tensor<i16>) -> i16
      %66 = "arith.extsi"(%65) : (i16) -> i64
      "linalg.yield"(%66) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %8 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg28: i64):
      %62 = "tensor.extract"(%7) : (tensor<i64>) -> i64
      %63 = "tensor.extract"(%6) : (tensor<i64>) -> i64
      %64 = "arith.addi"(%63, %62) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%64) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %9 = "tensor.expand_shape"(%arg3) <{reassociation = [[0, 1, 2]], static_output_shape = array<i64: 1, 1019, 8>}> : (tensor<8152xi16>) -> tensor<1x1019x8xi16>
    %10 = "tensor.empty"() : () -> tensor<1013x1019xi64>
    %11 = "linalg.generic"(%10) <{indexing_maps = [#map1], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg27: i64):
      "linalg.yield"(%4) : (i64) -> ()
    }) : (tensor<1013x1019xi64>) -> tensor<1013x1019xi64>
    %12 = "linalg.generic"(%arg1, %9, %11) <{indexing_maps = [#map2, #map3, #map4], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg24: i8, %arg25: i16, %arg26: i64):
      %58 = "arith.extsi"(%arg25) : (i16) -> i64
      %59 = "arith.extsi"(%arg24) : (i8) -> i64
      %60 = "arith.muli"(%59, %58) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %61 = "arith.addi"(%60, %arg26) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%61) : (i64) -> ()
    }) : (tensor<1013x1019x8xi8>, tensor<1x1019x8xi16>, tensor<1013x1019xi64>) -> tensor<1013x1019xi64>
    %13 = "tensor.empty"() : () -> tensor<1013xi64>
    %14 = "linalg.generic"(%13) <{indexing_maps = [#map5], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg23: i64):
      "linalg.yield"(%4) : (i64) -> ()
    }) : (tensor<1013xi64>) -> tensor<1013xi64>
    %15 = "linalg.generic"(%12, %arg2, %14) <{indexing_maps = [#map1, #map1, #map6], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg20: i64, %arg21: i16, %arg22: i64):
      %55 = "arith.extsi"(%arg21) : (i16) -> i64
      %56 = "arith.muli"(%arg20, %55) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %57 = "arith.addi"(%56, %arg22) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%57) : (i64) -> ()
    }) : (tensor<1013x1019xi64>, tensor<1013x1019xi16>, tensor<1013xi64>) -> tensor<1013xi64>
    %16 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg19: i64):
      "linalg.yield"(%3) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %17 = "linalg.generic"(%15, %16) <{indexing_maps = [#map5, #map7], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg17: i64, %arg18: i64):
      %51 = "arith.cmpi"(%arg17, %4) <{predicate = 5 : i64}> : (i64, i64) -> i1
      %52 = "arith.subi"(%4, %arg17) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %53 = "arith.select"(%51, %arg17, %52) : (i1, i64, i64) -> i64
      %54 = "arith.maxsi"(%53, %arg18) : (i64, i64) -> i64
      "linalg.yield"(%54) : (i64) -> ()
    }) : (tensor<1013xi64>, tensor<i64>) -> tensor<i64>
    %18 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg16: i64):
      %49 = "tensor.extract"(%17) : (tensor<i64>) -> i64
      %50 = "math.ctlz"(%49) : (i64) -> i64
      "linalg.yield"(%50) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %19 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg15: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %20 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg14: i64):
      %46 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %47 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %48 = "arith.subi"(%47, %46) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%48) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %21 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %22 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i64):
      %43 = "tensor.extract"(%21) : (tensor<i64>) -> i64
      %44 = "tensor.extract"(%20) : (tensor<i64>) -> i64
      %45 = "arith.subi"(%44, %43) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%45) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %23 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i64):
      "linalg.yield"(%4) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %24 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i64):
      %40 = "tensor.extract"(%23) : (tensor<i64>) -> i64
      %41 = "tensor.extract"(%22) : (tensor<i64>) -> i64
      %42 = "arith.maxsi"(%41, %40) : (i64, i64) -> i64
      "linalg.yield"(%42) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %25 = "linalg.generic"(%5) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i64):
      %37 = "tensor.extract"(%24) : (tensor<i64>) -> i64
      %38 = "tensor.extract"(%8) : (tensor<i64>) -> i64
      %39 = "arith.addi"(%38, %37) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%39) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %26 = "tensor.empty"() : () -> tensor<i16>
    %27 = "linalg.generic"(%26) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i16):
      %35 = "tensor.extract"(%25) : (tensor<i64>) -> i64
      %36 = "arith.trunci"(%35) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%36) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %28 = "tensor.empty"() : () -> tensor<1013xi16>
    %29 = "linalg.generic"(%15, %28) <{indexing_maps = [#map5, #map5], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg6: i64, %arg7: i16):
      %30 = "tensor.extract"(%24) : (tensor<i64>) -> i64
      %31 = "arith.cmpi"(%30, %1) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %32 = "arith.select"(%31, %30, %2) : (i1, i64, i64) -> i64
      %33 = "arith.shrsi"(%arg6, %32) : (i64, i64) -> i64
      %34 = "arith.trunci"(%33) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%34) : (i16) -> ()
    }) : (tensor<1013xi64>, tensor<1013xi16>) -> tensor<1013xi16>
    "func.return"(%27, %29) : (tensor<i16>, tensor<1013xi16>) -> ()
  }) : () -> ()
}) : () -> ()

