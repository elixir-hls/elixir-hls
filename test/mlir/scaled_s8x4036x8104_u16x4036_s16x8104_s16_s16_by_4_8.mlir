#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0, d1, d2, d3) -> (d0, d1, d2, d3)>
#map3 = affine_map<(d0, d1, d2, d3) -> (d1, d3)>
#map4 = affine_map<(d0, d1, d2, d3) -> (d0, d2)>
#map5 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<4036x8104xi8>, tensor<4036xi16>, tensor<8104xi16>, tensor<i16>, tensor<i16>) -> (tensor<i16>, tensor<4036xi16>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<4036x8104xi8>, %arg2: tensor<4036xi16>, %arg3: tensor<8104xi16>, %arg4: tensor<i16>, %arg5: tensor<i16>):
    %0 = "arith.constant"() <{value = 49 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = 8 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = -9223372036854775808 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %5 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %6 = "tensor.empty"() : () -> tensor<i64>
    %7 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg28: i64):
      %71 = "tensor.extract"(%arg5) : (tensor<i16>) -> i16
      %72 = "arith.extsi"(%71) : (i16) -> i64
      "linalg.yield"(%72) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %8 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg27: i64):
      %69 = "tensor.extract"(%arg4) : (tensor<i16>) -> i16
      %70 = "arith.extsi"(%69) : (i16) -> i64
      "linalg.yield"(%70) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %9 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg26: i64):
      %66 = "tensor.extract"(%8) : (tensor<i64>) -> i64
      %67 = "tensor.extract"(%7) : (tensor<i64>) -> i64
      %68 = "arith.addi"(%67, %66) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%68) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %10 = "tensor.empty"() : () -> tensor<4036xi64>
    %11 = "linalg.generic"(%10) <{indexing_maps = [#map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg25: i64):
      "linalg.yield"(%5) : (i64) -> ()
    }) : (tensor<4036xi64>) -> tensor<4036xi64>
    %12 = "tensor.empty"() : () -> tensor<1009x1013x4x8xi8>
    %13 = "linalg.pack"(%arg1, %12) <{inner_dims_pos = array<i64: 0, 1>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 4, 8>}> : (tensor<4036x8104xi8>, tensor<1009x1013x4x8xi8>) -> tensor<1009x1013x4x8xi8>
    %14 = "tensor.empty"() : () -> tensor<1013x8xi16>
    %15 = "linalg.pack"(%arg3, %14) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 8>}> : (tensor<8104xi16>, tensor<1013x8xi16>) -> tensor<1013x8xi16>
    %16 = "tensor.empty"() : () -> tensor<1009x4xi64>
    %17 = "linalg.pack"(%11, %16) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 4>}> : (tensor<4036xi64>, tensor<1009x4xi64>) -> tensor<1009x4xi64>
    %18 = "linalg.generic"(%13, %15, %17) <{indexing_maps = [#map2, #map3, #map4], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg22: i8, %arg23: i16, %arg24: i64):
      %62 = "arith.extsi"(%arg22) : (i8) -> i64
      %63 = "arith.extsi"(%arg23) : (i16) -> i64
      %64 = "arith.muli"(%62, %63) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %65 = "arith.addi"(%arg24, %64) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%65) : (i64) -> ()
    }) : (tensor<1009x1013x4x8xi8>, tensor<1013x8xi16>, tensor<1009x4xi64>) -> tensor<1009x4xi64>
    %19 = "linalg.unpack"(%18, %10) <{inner_dims_pos = array<i64: 0>, static_inner_tiles = array<i64: 4>}> : (tensor<1009x4xi64>, tensor<4036xi64>) -> tensor<4036xi64>
    %20 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg21: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %21 = "linalg.generic"(%19, %arg2, %10) <{indexing_maps = [#map1, #map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg18: i64, %arg19: i16, %arg20: i64):
      %56 = "tensor.extract"(%20) : (tensor<i64>) -> i64
      %57 = "arith.extui"(%arg19) : (i16) -> i64
      %58 = "arith.muli"(%arg18, %57) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %59 = "arith.cmpi"(%56, %3) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %60 = "arith.select"(%59, %56, %4) : (i1, i64, i64) -> i64
      %61 = "arith.shrsi"(%58, %60) : (i64, i64) -> i64
      "linalg.yield"(%61) : (i64) -> ()
    }) : (tensor<4036xi64>, tensor<4036xi16>, tensor<4036xi64>) -> tensor<4036xi64>
    %22 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg17: i64):
      "linalg.yield"(%2) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %23 = "linalg.generic"(%21, %22) <{indexing_maps = [#map1, #map5], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg15: i64, %arg16: i64):
      %52 = "arith.cmpi"(%arg15, %5) <{predicate = 5 : i64}> : (i64, i64) -> i1
      %53 = "arith.subi"(%5, %arg15) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %54 = "arith.select"(%52, %arg15, %53) : (i1, i64, i64) -> i64
      %55 = "arith.maxsi"(%54, %arg16) : (i64, i64) -> i64
      "linalg.yield"(%55) : (i64) -> ()
    }) : (tensor<4036xi64>, tensor<i64>) -> tensor<i64>
    %24 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg14: i64):
      %50 = "tensor.extract"(%23) : (tensor<i64>) -> i64
      %51 = "math.ctlz"(%50) : (i64) -> i64
      "linalg.yield"(%51) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %25 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %26 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i64):
      %47 = "tensor.extract"(%24) : (tensor<i64>) -> i64
      %48 = "tensor.extract"(%25) : (tensor<i64>) -> i64
      %49 = "arith.subi"(%48, %47) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%49) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %27 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i64):
      "linalg.yield"(%5) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %28 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i64):
      %44 = "tensor.extract"(%27) : (tensor<i64>) -> i64
      %45 = "tensor.extract"(%26) : (tensor<i64>) -> i64
      %46 = "arith.maxsi"(%45, %44) : (i64, i64) -> i64
      "linalg.yield"(%46) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %29 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i64):
      %41 = "tensor.extract"(%28) : (tensor<i64>) -> i64
      %42 = "tensor.extract"(%9) : (tensor<i64>) -> i64
      %43 = "arith.subi"(%42, %41) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%43) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %30 = "tensor.empty"() : () -> tensor<i16>
    %31 = "linalg.generic"(%30) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i16):
      %39 = "tensor.extract"(%29) : (tensor<i64>) -> i64
      %40 = "arith.trunci"(%39) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%40) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %32 = "tensor.empty"() : () -> tensor<4036xi16>
    %33 = "linalg.generic"(%21, %32) <{indexing_maps = [#map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg6: i64, %arg7: i16):
      %34 = "tensor.extract"(%28) : (tensor<i64>) -> i64
      %35 = "arith.cmpi"(%34, %3) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %36 = "arith.select"(%35, %34, %4) : (i1, i64, i64) -> i64
      %37 = "arith.shrsi"(%arg6, %36) : (i64, i64) -> i64
      %38 = "arith.trunci"(%37) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%38) : (i16) -> ()
    }) : (tensor<4036xi64>, tensor<4036xi16>) -> tensor<4036xi16>
    "func.return"(%31, %33) : (tensor<i16>, tensor<4036xi16>) -> ()
  }) : () -> ()
}) : () -> ()

