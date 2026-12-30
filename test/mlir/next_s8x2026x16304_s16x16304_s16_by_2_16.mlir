#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<(d0, d1, d2, d3) -> (d0, d1, d2, d3)>
#map2 = affine_map<(d0, d1, d2, d3) -> (d1, d3)>
#map3 = affine_map<(d0, d1, d2, d3) -> (d0, d2)>
#map4 = affine_map<() -> ()>
#map5 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<2026x16304xi8>, tensor<16304xi16>, tensor<i16>) -> (tensor<i16>, tensor<2026xi16>, tensor<i32>, tensor<i64>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<2026x16304xi8>, %arg2: tensor<16304xi16>, %arg3: tensor<i16>):
    %0 = "arith.constant"() <{value = 15 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = 0 : i32}> : () -> i32
    %4 = "arith.constant"() <{value = -9223372036854775808 : i64}> : () -> i64
    %5 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %6 = "tensor.empty"() : () -> tensor<2026xi64>
    %7 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg28: i64):
      "linalg.yield"(%5) : (i64) -> ()
    }) : (tensor<2026xi64>) -> tensor<2026xi64>
    %8 = "tensor.empty"() : () -> tensor<1013x1019x2x16xi8>
    %9 = "linalg.pack"(%arg1, %8) <{inner_dims_pos = array<i64: 0, 1>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 2, 16>}> : (tensor<2026x16304xi8>, tensor<1013x1019x2x16xi8>) -> tensor<1013x1019x2x16xi8>
    %10 = "tensor.empty"() : () -> tensor<1019x16xi16>
    %11 = "linalg.pack"(%arg2, %10) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 16>}> : (tensor<16304xi16>, tensor<1019x16xi16>) -> tensor<1019x16xi16>
    %12 = "tensor.empty"() : () -> tensor<1013x2xi64>
    %13 = "linalg.pack"(%7, %12) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 2>}> : (tensor<2026xi64>, tensor<1013x2xi64>) -> tensor<1013x2xi64>
    %14 = "linalg.generic"(%9, %11, %13) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg25: i8, %arg26: i16, %arg27: i64):
      %73 = "arith.extsi"(%arg25) : (i8) -> i64
      %74 = "arith.extsi"(%arg26) : (i16) -> i64
      %75 = "arith.muli"(%73, %74) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %76 = "arith.addi"(%arg27, %75) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%76) : (i64) -> ()
    }) : (tensor<1013x1019x2x16xi8>, tensor<1019x16xi16>, tensor<1013x2xi64>) -> tensor<1013x2xi64>
    %15 = "linalg.unpack"(%14, %6) <{inner_dims_pos = array<i64: 0>, static_inner_tiles = array<i64: 2>}> : (tensor<1013x2xi64>, tensor<2026xi64>) -> tensor<2026xi64>
    %16 = "tensor.empty"() : () -> tensor<i64>
    %17 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg24: i64):
      "linalg.yield"(%4) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %18 = "linalg.generic"(%15, %17) <{indexing_maps = [#map, #map5], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg22: i64, %arg23: i64):
      %69 = "arith.cmpi"(%arg22, %5) <{predicate = 5 : i64}> : (i64, i64) -> i1
      %70 = "arith.subi"(%5, %arg22) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %71 = "arith.select"(%69, %arg22, %70) : (i1, i64, i64) -> i64
      %72 = "arith.maxsi"(%71, %arg23) : (i64, i64) -> i64
      "linalg.yield"(%72) : (i64) -> ()
    }) : (tensor<2026xi64>, tensor<i64>) -> tensor<i64>
    %19 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg21: i64):
      %67 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %68 = "math.ctlz"(%67) : (i64) -> i64
      "linalg.yield"(%68) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %20 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg20: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %21 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg19: i64):
      %64 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %65 = "tensor.extract"(%20) : (tensor<i64>) -> i64
      %66 = "arith.subi"(%65, %64) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%66) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %22 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg18: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %23 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg17: i64):
      %61 = "tensor.extract"(%22) : (tensor<i64>) -> i64
      %62 = "tensor.extract"(%21) : (tensor<i64>) -> i64
      %63 = "arith.subi"(%62, %61) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%63) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %24 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg16: i64):
      "linalg.yield"(%5) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %25 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg15: i64):
      %58 = "tensor.extract"(%24) : (tensor<i64>) -> i64
      %59 = "tensor.extract"(%23) : (tensor<i64>) -> i64
      %60 = "arith.maxsi"(%59, %58) : (i64, i64) -> i64
      "linalg.yield"(%60) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %26 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg14: i64):
      %56 = "tensor.extract"(%arg3) : (tensor<i16>) -> i16
      %57 = "arith.extsi"(%56) : (i16) -> i64
      "linalg.yield"(%57) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %27 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i64):
      %53 = "tensor.extract"(%25) : (tensor<i64>) -> i64
      %54 = "tensor.extract"(%26) : (tensor<i64>) -> i64
      %55 = "arith.addi"(%54, %53) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%55) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %28 = "tensor.empty"() : () -> tensor<i16>
    %29 = "linalg.generic"(%28) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i16):
      %51 = "tensor.extract"(%27) : (tensor<i64>) -> i64
      %52 = "arith.trunci"(%51) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%52) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %30 = "tensor.empty"() : () -> tensor<2026xi16>
    %31 = "linalg.generic"(%15, %30) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg10: i64, %arg11: i16):
      %46 = "tensor.extract"(%25) : (tensor<i64>) -> i64
      %47 = "arith.cmpi"(%46, %1) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %48 = "arith.select"(%47, %46, %2) : (i1, i64, i64) -> i64
      %49 = "arith.shrsi"(%arg10, %48) : (i64, i64) -> i64
      %50 = "arith.trunci"(%49) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%50) : (i16) -> ()
    }) : (tensor<2026xi64>, tensor<2026xi16>) -> tensor<2026xi16>
    %32 = "tensor.empty"() : () -> tensor<i32>
    %33 = "linalg.generic"(%32) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i32):
      "linalg.yield"(%3) : (i32) -> ()
    }) : (tensor<i32>) -> tensor<i32>
    %34:2 = "linalg.generic"(%15, %17, %33) <{indexing_maps = [#map, #map5, #map5], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 2>}> ({
    ^bb0(%arg6: i64, %arg7: i64, %arg8: i32):
      %37 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %38 = "arith.index_cast"(%37) : (index) -> i32
      %39 = "arith.cmpi"(%arg7, %arg6) <{predicate = 4 : i64}> : (i64, i64) -> i1
      %40 = "arith.maxsi"(%arg7, %arg6) : (i64, i64) -> i64
      %41 = "arith.cmpi"(%arg7, %arg6) <{predicate = 0 : i64}> : (i64, i64) -> i1
      %42 = "arith.cmpi"(%arg8, %38) <{predicate = 2 : i64}> : (i32, i32) -> i1
      %43 = "arith.andi"(%41, %42) : (i1, i1) -> i1
      %44 = "arith.ori"(%39, %43) : (i1, i1) -> i1
      %45 = "arith.select"(%44, %arg8, %38) : (i1, i32, i32) -> i32
      "linalg.yield"(%40, %45) : (i64, i32) -> ()
    }) : (tensor<2026xi64>, tensor<i64>, tensor<i32>) -> (tensor<i64>, tensor<i32>)
    %35 = "linalg.generic"(%15, %17) <{indexing_maps = [#map, #map5], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg4: i64, %arg5: i64):
      %36 = "arith.maxsi"(%arg4, %arg5) : (i64, i64) -> i64
      "linalg.yield"(%36) : (i64) -> ()
    }) : (tensor<2026xi64>, tensor<i64>) -> tensor<i64>
    "func.return"(%29, %31, %34#1, %35) : (tensor<i16>, tensor<2026xi16>, tensor<i32>, tensor<i64>) -> ()
  }) : () -> ()
}) : () -> ()

