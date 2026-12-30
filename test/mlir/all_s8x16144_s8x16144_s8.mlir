#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi8>, tensor<16144xi8>, tensor<i8>) -> (tensor<i8>, tensor<16144xi64>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi8>, %arg2: tensor<16144xi8>, %arg3: tensor<i8>):
    %0 = "arith.constant"() <{value = 5 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = -1 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = 100 : i32}> : () -> i32
    %4 = "arith.constant"() <{value = 3 : i32}> : () -> i32
    %5 = "arith.constant"() <{value = 0 : i8}> : () -> i8
    %6 = "arith.constant"() <{value = 0 : i32}> : () -> i32
    %7 = "tensor.empty"() : () -> tensor<i32>
    %8 = "linalg.generic"(%7) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i32):
      %75 = "tensor.extract"(%arg3) : (tensor<i8>) -> i8
      %76 = "arith.extsi"(%75) : (i8) -> i32
      "linalg.yield"(%76) : (i32) -> ()
    }) : (tensor<i32>) -> tensor<i32>
    %9 = "tensor.empty"() : () -> tensor<i1>
    %10 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i1):
      %73 = "tensor.extract"(%8) : (tensor<i32>) -> i32
      %74 = "arith.cmpi"(%73, %6) <{predicate = 1 : i64}> : (i32, i32) -> i1
      "linalg.yield"(%74) : (i1) -> ()
    }) : (tensor<i1>) -> tensor<i1>
    %11 = "tensor.empty"() : () -> tensor<i8>
    %12 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i8):
      %71 = "tensor.extract"(%10) : (tensor<i1>) -> i1
      %72 = "arith.extui"(%71) : (i1) -> i8
      "linalg.yield"(%72) : (i8) -> ()
    }) : (tensor<i8>) -> tensor<i8>
    %13 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i1):
      %69 = "tensor.extract"(%12) : (tensor<i8>) -> i8
      %70 = "arith.cmpi"(%69, %5) <{predicate = 1 : i64}> : (i8, i8) -> i1
      "linalg.yield"(%70) : (i1) -> ()
    }) : (tensor<i1>) -> tensor<i1>
    %14 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i8):
      %67 = "tensor.extract"(%13) : (tensor<i1>) -> i1
      %68 = "arith.extui"(%67) : (i1) -> i8
      "linalg.yield"(%68) : (i8) -> ()
    }) : (tensor<i8>) -> tensor<i8>
    %15 = "tensor.empty"() : () -> tensor<i16>
    %16 = "linalg.generic"(%15) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i16):
      %65 = "tensor.extract"(%arg3) : (tensor<i8>) -> i8
      %66 = "arith.extsi"(%65) : (i8) -> i16
      "linalg.yield"(%66) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %17 = "tensor.empty"() : () -> tensor<16144xi64>
    %18 = "tensor.empty"() : () -> tensor<i64>
    %19 = "linalg.generic"(%18) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %20 = "linalg.generic"(%arg1, %arg2, %17) <{indexing_maps = [#map1, #map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg4: i8, %arg5: i8, %arg6: i64):
      %21 = "arith.extsi"(%arg5) : (i8) -> i64
      %22 = "arith.extsi"(%arg4) : (i8) -> i64
      %23 = "arith.muli"(%22, %21) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %24 = "arith.trunci"(%23) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i8
      %25 = "arith.extsi"(%24) : (i8) -> i64
      %26 = "arith.extsi"(%arg5) : (i8) -> i16
      %27 = "arith.extsi"(%arg4) : (i8) -> i16
      %28 = "math.ctlz"(%arg5) : (i8) -> i8
      %29 = "arith.extui"(%28) : (i8) -> i64
      %30 = "math.ctlz"(%arg4) : (i8) -> i8
      %31 = "arith.extsi"(%30) : (i8) -> i64
      %32 = "arith.xori"(%21, %1) : (i64, i64) -> i64
      %33 = "arith.subi"(%2, %22) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %34 = "arith.minsi"(%33, %32) : (i64, i64) -> i64
      %35 = "arith.addi"(%34, %31) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %36 = "arith.subi"(%35, %29) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %37 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %38 = "arith.subi"(%36, %37) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %39 = "arith.andi"(%36, %21) : (i64, i64) -> i64
      %40 = "arith.extsi"(%arg5) : (i8) -> i32
      %41 = "arith.cmpi"(%40, %3) <{predicate = 5 : i64}> : (i32, i32) -> i1
      %42 = "arith.extsi"(%arg4) : (i8) -> i32
      %43 = "arith.cmpi"(%42, %4) <{predicate = 2 : i64}> : (i32, i32) -> i1
      %44 = "arith.cmpi"(%arg4, %arg5) <{predicate = 0 : i64}> : (i8, i8) -> i1
      %45 = "arith.xori"(%44, %43) : (i1, i1) -> i1
      %46 = "arith.ori"(%45, %41) : (i1, i1) -> i1
      %47 = "arith.select"(%46, %39, %38) : (i1, i64, i64) -> i64
      %48 = "arith.xori"(%arg4, %arg5) : (i8, i8) -> i8
      %49 = "arith.extsi"(%48) : (i8) -> i64
      %50 = "arith.ori"(%arg4, %arg5) : (i8, i8) -> i8
      %51 = "arith.extsi"(%50) : (i8) -> i64
      %52 = "tensor.extract"(%16) : (tensor<i16>) -> i16
      %53 = "arith.cmpi"(%27, %52) <{predicate = 3 : i64}> : (i16, i16) -> i1
      %54 = "arith.extui"(%53) : (i1) -> i32
      %55 = "arith.cmpi"(%54, %6) <{predicate = 0 : i64}> : (i32, i32) -> i1
      %56 = "tensor.extract"(%14) : (tensor<i8>) -> i8
      %57 = "arith.cmpi"(%27, %26) <{predicate = 4 : i64}> : (i16, i16) -> i1
      %58 = "arith.extui"(%57) : (i1) -> i8
      %59 = "arith.andi"(%58, %56) : (i8, i8) -> i8
      %60 = "arith.cmpi"(%59, %5) <{predicate = 1 : i64}> : (i8, i8) -> i1
      %61 = "arith.ori"(%60, %55) : (i1, i1) -> i1
      %62 = "arith.select"(%61, %51, %49) : (i1, i64, i64) -> i64
      %63 = "arith.addi"(%62, %47) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %64 = "arith.addi"(%63, %25) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%64) : (i64) -> ()
    }) : (tensor<16144xi8>, tensor<16144xi8>, tensor<16144xi64>) -> tensor<16144xi64>
    "func.return"(%arg3, %20) : (tensor<i8>, tensor<16144xi64>) -> ()
  }) : () -> ()
}) : () -> ()

