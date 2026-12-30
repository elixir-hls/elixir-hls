#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0, d1, d2, d3) -> (d0, d1, d2, d3)>
#map3 = affine_map<(d0, d1, d2, d3) -> (d1, d3)>
#map4 = affine_map<(d0, d1, d2, d3) -> (d0, d2)>
#map5 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<4036x8104xi8>, tensor<4036xi16>, tensor<8104xi16>, tensor<i16>, tensor<i16>) -> (tensor<i16>, tensor<4036xi16>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<4036x8104xi8>, %arg2: tensor<4036xi16>, %arg3: tensor<8104xi16>, %arg4: tensor<i16>, %arg5: tensor<i16>):
    %0 = "arith.constant"() <{value = 32767 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = -32768 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 1 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = 15 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 8 : i64}> : () -> i64
    %5 = "arith.constant"() <{value = 0 : i8}> : () -> i8
    %6 = "arith.constant"() <{value = -9223372036854775808 : i64}> : () -> i64
    %7 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %8 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %9 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %10 = "tensor.empty"() : () -> tensor<i64>
    %11 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg38: i64):
      %114 = "tensor.extract"(%arg5) : (tensor<i16>) -> i16
      %115 = "arith.extsi"(%114) : (i16) -> i64
      "linalg.yield"(%115) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %12 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg37: i64):
      %112 = "tensor.extract"(%arg4) : (tensor<i16>) -> i16
      %113 = "arith.extsi"(%112) : (i16) -> i64
      "linalg.yield"(%113) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %13 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg36: i64):
      %109 = "tensor.extract"(%12) : (tensor<i64>) -> i64
      %110 = "tensor.extract"(%11) : (tensor<i64>) -> i64
      %111 = "arith.addi"(%110, %109) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%111) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %14 = "tensor.empty"() : () -> tensor<4036xi64>
    %15 = "linalg.generic"(%14) <{indexing_maps = [#map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg35: i64):
      "linalg.yield"(%9) : (i64) -> ()
    }) : (tensor<4036xi64>) -> tensor<4036xi64>
    %16 = "tensor.empty"() : () -> tensor<1009x1013x4x8xi8>
    %17 = "linalg.pack"(%arg1, %16) <{inner_dims_pos = array<i64: 0, 1>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 4, 8>}> : (tensor<4036x8104xi8>, tensor<1009x1013x4x8xi8>) -> tensor<1009x1013x4x8xi8>
    %18 = "tensor.empty"() : () -> tensor<1013x8xi16>
    %19 = "linalg.pack"(%arg3, %18) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 8>}> : (tensor<8104xi16>, tensor<1013x8xi16>) -> tensor<1013x8xi16>
    %20 = "tensor.empty"() : () -> tensor<1009x4xi64>
    %21 = "linalg.pack"(%15, %20) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 4>}> : (tensor<4036xi64>, tensor<1009x4xi64>) -> tensor<1009x4xi64>
    %22 = "linalg.generic"(%17, %19, %21) <{indexing_maps = [#map2, #map3, #map4], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg32: i8, %arg33: i16, %arg34: i64):
      %105 = "arith.extsi"(%arg32) : (i8) -> i64
      %106 = "arith.extsi"(%arg33) : (i16) -> i64
      %107 = "arith.muli"(%105, %106) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %108 = "arith.addi"(%arg34, %107) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%108) : (i64) -> ()
    }) : (tensor<1009x1013x4x8xi8>, tensor<1013x8xi16>, tensor<1009x4xi64>) -> tensor<1009x4xi64>
    %23 = "linalg.unpack"(%22, %14) <{inner_dims_pos = array<i64: 0>, static_inner_tiles = array<i64: 4>}> : (tensor<1009x4xi64>, tensor<4036xi64>) -> tensor<4036xi64>
    %24 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg31: i64):
      "linalg.yield"(%4) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %25 = "linalg.generic"(%23, %arg2, %14) <{indexing_maps = [#map1, #map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg28: i64, %arg29: i16, %arg30: i64):
      %99 = "tensor.extract"(%24) : (tensor<i64>) -> i64
      %100 = "arith.extui"(%arg29) : (i16) -> i64
      %101 = "arith.muli"(%arg28, %100) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %102 = "arith.cmpi"(%99, %7) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %103 = "arith.select"(%102, %99, %8) : (i1, i64, i64) -> i64
      %104 = "arith.shrsi"(%101, %103) : (i64, i64) -> i64
      "linalg.yield"(%104) : (i64) -> ()
    }) : (tensor<4036xi64>, tensor<4036xi16>, tensor<4036xi64>) -> tensor<4036xi64>
    %26 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg27: i64):
      "linalg.yield"(%6) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %27 = "linalg.generic"(%25, %26) <{indexing_maps = [#map1, #map5], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg25: i64, %arg26: i64):
      %95 = "arith.cmpi"(%arg25, %9) <{predicate = 5 : i64}> : (i64, i64) -> i1
      %96 = "arith.subi"(%9, %arg25) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %97 = "arith.select"(%95, %arg25, %96) : (i1, i64, i64) -> i64
      %98 = "arith.maxsi"(%97, %arg26) : (i64, i64) -> i64
      "linalg.yield"(%98) : (i64) -> ()
    }) : (tensor<4036xi64>, tensor<i64>) -> tensor<i64>
    %28 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg24: i64):
      %93 = "tensor.extract"(%27) : (tensor<i64>) -> i64
      %94 = "math.ctlz"(%93) : (i64) -> i64
      "linalg.yield"(%94) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %29 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg23: i64):
      "linalg.yield"(%7) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %30 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg22: i64):
      %90 = "tensor.extract"(%28) : (tensor<i64>) -> i64
      %91 = "tensor.extract"(%29) : (tensor<i64>) -> i64
      %92 = "arith.subi"(%91, %90) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%92) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %31 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg21: i64):
      "linalg.yield"(%3) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %32 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg20: i64):
      %87 = "tensor.extract"(%31) : (tensor<i64>) -> i64
      %88 = "tensor.extract"(%30) : (tensor<i64>) -> i64
      %89 = "arith.subi"(%88, %87) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%89) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %33 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg19: i64):
      "linalg.yield"(%9) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %34 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg18: i64):
      %84 = "tensor.extract"(%33) : (tensor<i64>) -> i64
      %85 = "tensor.extract"(%32) : (tensor<i64>) -> i64
      %86 = "arith.maxsi"(%85, %84) : (i64, i64) -> i64
      "linalg.yield"(%86) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %35 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg17: i64):
      %81 = "tensor.extract"(%34) : (tensor<i64>) -> i64
      %82 = "tensor.extract"(%13) : (tensor<i64>) -> i64
      %83 = "arith.subi"(%82, %81) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%83) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %36 = "tensor.empty"() : () -> tensor<i16>
    %37 = "linalg.generic"(%36) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg16: i16):
      %79 = "tensor.extract"(%35) : (tensor<i64>) -> i64
      %80 = "arith.trunci"(%79) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%80) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %38 = "tensor.empty"() : () -> tensor<i1>
    %39 = "linalg.generic"(%38) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg15: i1):
      %76 = "tensor.extract"(%33) : (tensor<i64>) -> i64
      %77 = "tensor.extract"(%34) : (tensor<i64>) -> i64
      %78 = "arith.cmpi"(%77, %76) <{predicate = 0 : i64}> : (i64, i64) -> i1
      "linalg.yield"(%78) : (i1) -> ()
    }) : (tensor<i1>) -> tensor<i1>
    %40 = "tensor.empty"() : () -> tensor<i8>
    %41 = "linalg.generic"(%40) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg14: i8):
      %74 = "tensor.extract"(%39) : (tensor<i1>) -> i1
      %75 = "arith.extui"(%74) : (i1) -> i8
      "linalg.yield"(%75) : (i8) -> ()
    }) : (tensor<i8>) -> tensor<i8>
    %42 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i64):
      "linalg.yield"(%2) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %43 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i64):
      %71 = "tensor.extract"(%42) : (tensor<i64>) -> i64
      %72 = "tensor.extract"(%34) : (tensor<i64>) -> i64
      %73 = "arith.subi"(%72, %71) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%73) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %44 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i64):
      %68 = "tensor.extract"(%33) : (tensor<i64>) -> i64
      %69 = "tensor.extract"(%43) : (tensor<i64>) -> i64
      %70 = "arith.maxsi"(%69, %68) : (i64, i64) -> i64
      "linalg.yield"(%70) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %45 = "linalg.generic"(%38) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i1):
      %66 = "tensor.extract"(%41) : (tensor<i8>) -> i8
      %67 = "arith.cmpi"(%66, %5) <{predicate = 1 : i64}> : (i8, i8) -> i1
      "linalg.yield"(%67) : (i1) -> ()
    }) : (tensor<i1>) -> tensor<i1>
    %46 = "tensor.extract"(%45) : (tensor<i1>) -> i1
    %47 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %48 = "linalg.generic"(%10) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %49 = "tensor.extract"(%47) : (tensor<i64>) -> i64
    %50 = "tensor.extract"(%48) : (tensor<i64>) -> i64
    %51 = "tensor.empty"() : () -> tensor<4036xi16>
    %52 = "linalg.generic"(%25, %51) <{indexing_maps = [#map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg6: i64, %arg7: i16):
      %53 = "tensor.extract"(%42) : (tensor<i64>) -> i64
      %54 = "tensor.extract"(%44) : (tensor<i64>) -> i64
      %55 = "arith.cmpi"(%54, %7) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %56 = "arith.select"(%55, %54, %8) : (i1, i64, i64) -> i64
      %57 = "arith.shrsi"(%arg6, %56) : (i64, i64) -> i64
      %58 = "arith.addi"(%53, %57) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %59 = "arith.cmpi"(%53, %7) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %60 = "arith.select"(%59, %53, %8) : (i1, i64, i64) -> i64
      %61 = "arith.shrsi"(%58, %60) : (i64, i64) -> i64
      %62 = "arith.select"(%46, %arg6, %61) : (i1, i64, i64) -> i64
      %63 = "arith.maxsi"(%49, %62) : (i64, i64) -> i64
      %64 = "arith.minsi"(%63, %50) : (i64, i64) -> i64
      %65 = "arith.trunci"(%64) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%65) : (i16) -> ()
    }) : (tensor<4036xi64>, tensor<4036xi16>) -> tensor<4036xi16>
    "func.return"(%37, %52) : (tensor<i16>, tensor<4036xi16>) -> ()
  }) : () -> ()
}) : () -> ()

