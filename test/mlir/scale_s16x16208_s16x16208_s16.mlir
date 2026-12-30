#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>, tensor<16208xi16>, tensor<i16>) -> (tensor<i16>, tensor<16208xi16>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>, %arg2: tensor<16208xi16>, %arg3: tensor<i16>):
    %0 = "arith.constant"() <{value = 32767 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = -32768 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 1 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = 49 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 0 : i8}> : () -> i8
    %5 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %6 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %7 = "arith.constant"() <{value = -9223372036854775808 : i64}> : () -> i64
    %8 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %9 = "tensor.empty"() : () -> tensor<i64>
    %10 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg27: i64):
      %84 = "tensor.extract"(%arg3) : (tensor<i16>) -> i16
      %85 = "arith.extsi"(%84) : (i16) -> i64
      "linalg.yield"(%85) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %11 = "tensor.empty"() : () -> tensor<16208xi64>
    %12 = "linalg.generic"(%arg1, %arg2, %11) <{indexing_maps = [#map1, #map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg24: i16, %arg25: i16, %arg26: i64):
      %81 = "arith.extsi"(%arg25) : (i16) -> i64
      %82 = "arith.extsi"(%arg24) : (i16) -> i64
      %83 = "arith.muli"(%82, %81) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%83) : (i64) -> ()
    }) : (tensor<16208xi16>, tensor<16208xi16>, tensor<16208xi64>) -> tensor<16208xi64>
    %13 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg23: i64):
      "linalg.yield"(%7) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %14 = "linalg.generic"(%12, %13) <{indexing_maps = [#map1, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg21: i64, %arg22: i64):
      %77 = "arith.cmpi"(%arg21, %8) <{predicate = 5 : i64}> : (i64, i64) -> i1
      %78 = "arith.subi"(%8, %arg21) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %79 = "arith.select"(%77, %arg21, %78) : (i1, i64, i64) -> i64
      %80 = "arith.maxsi"(%79, %arg22) : (i64, i64) -> i64
      "linalg.yield"(%80) : (i64) -> ()
    }) : (tensor<16208xi64>, tensor<i64>) -> tensor<i64>
    %15 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg20: i64):
      %75 = "tensor.extract"(%14) : (tensor<i64>) -> i64
      %76 = "math.ctlz"(%75) : (i64) -> i64
      "linalg.yield"(%76) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %16 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg19: i64):
      "linalg.yield"(%3) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %17 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg18: i64):
      %72 = "tensor.extract"(%15) : (tensor<i64>) -> i64
      %73 = "tensor.extract"(%16) : (tensor<i64>) -> i64
      %74 = "arith.subi"(%73, %72) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%74) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %18 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg17: i64):
      "linalg.yield"(%8) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %19 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg16: i64):
      %69 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %70 = "tensor.extract"(%17) : (tensor<i64>) -> i64
      %71 = "arith.maxsi"(%70, %69) : (i64, i64) -> i64
      "linalg.yield"(%71) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %20 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg15: i64):
      %66 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %67 = "tensor.extract"(%10) : (tensor<i64>) -> i64
      %68 = "arith.subi"(%67, %66) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%68) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %21 = "tensor.empty"() : () -> tensor<i16>
    %22 = "linalg.generic"(%21) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg14: i16):
      %64 = "tensor.extract"(%20) : (tensor<i64>) -> i64
      %65 = "arith.trunci"(%64) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%65) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %23 = "tensor.empty"() : () -> tensor<i1>
    %24 = "linalg.generic"(%23) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i1):
      %61 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %62 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %63 = "arith.cmpi"(%62, %61) <{predicate = 0 : i64}> : (i64, i64) -> i1
      "linalg.yield"(%63) : (i1) -> ()
    }) : (tensor<i1>) -> tensor<i1>
    %25 = "tensor.empty"() : () -> tensor<i8>
    %26 = "linalg.generic"(%25) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i8):
      %59 = "tensor.extract"(%24) : (tensor<i1>) -> i1
      %60 = "arith.extui"(%59) : (i1) -> i8
      "linalg.yield"(%60) : (i8) -> ()
    }) : (tensor<i8>) -> tensor<i8>
    %27 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i64):
      "linalg.yield"(%2) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %28 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i64):
      %56 = "tensor.extract"(%27) : (tensor<i64>) -> i64
      %57 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %58 = "arith.subi"(%57, %56) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%58) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %29 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i64):
      %53 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %54 = "tensor.extract"(%28) : (tensor<i64>) -> i64
      %55 = "arith.maxsi"(%54, %53) : (i64, i64) -> i64
      "linalg.yield"(%55) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %30 = "linalg.generic"(%23) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i1):
      %51 = "tensor.extract"(%26) : (tensor<i8>) -> i8
      %52 = "arith.cmpi"(%51, %4) <{predicate = 1 : i64}> : (i8, i8) -> i1
      "linalg.yield"(%52) : (i1) -> ()
    }) : (tensor<i1>) -> tensor<i1>
    %31 = "tensor.extract"(%30) : (tensor<i1>) -> i1
    %32 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %33 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %34 = "tensor.extract"(%32) : (tensor<i64>) -> i64
    %35 = "tensor.extract"(%33) : (tensor<i64>) -> i64
    %36 = "tensor.empty"() : () -> tensor<16208xi16>
    %37 = "linalg.generic"(%12, %36) <{indexing_maps = [#map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg4: i64, %arg5: i16):
      %38 = "tensor.extract"(%27) : (tensor<i64>) -> i64
      %39 = "tensor.extract"(%29) : (tensor<i64>) -> i64
      %40 = "arith.cmpi"(%39, %5) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %41 = "arith.select"(%40, %39, %6) : (i1, i64, i64) -> i64
      %42 = "arith.shrsi"(%arg4, %41) : (i64, i64) -> i64
      %43 = "arith.addi"(%38, %42) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %44 = "arith.cmpi"(%38, %5) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %45 = "arith.select"(%44, %38, %6) : (i1, i64, i64) -> i64
      %46 = "arith.shrsi"(%43, %45) : (i64, i64) -> i64
      %47 = "arith.select"(%31, %arg4, %46) : (i1, i64, i64) -> i64
      %48 = "arith.maxsi"(%34, %47) : (i64, i64) -> i64
      %49 = "arith.minsi"(%48, %35) : (i64, i64) -> i64
      %50 = "arith.trunci"(%49) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%50) : (i16) -> ()
    }) : (tensor<16208xi64>, tensor<16208xi16>) -> tensor<16208xi16>
    "func.return"(%22, %37) : (tensor<i16>, tensor<16208xi16>) -> ()
  }) : () -> ()
}) : () -> ()

