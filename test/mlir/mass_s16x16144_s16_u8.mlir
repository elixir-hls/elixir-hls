#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16144xi16>, tensor<i16>, tensor<i8>) -> tensor<i64>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16144xi16>, %arg2: tensor<i16>, %arg3: tensor<i8>):
    %0 = "arith.constant"() <{value = 7 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = 10 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 65535 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 64 : index}> : () -> index
    %5 = "arith.constant"() <{value = 0 : index}> : () -> index
    %6 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %7 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %8 = "arith.constant"() <{value = dense<[-300, -263, -152, 33, 292, 625, 32, 513, 68, 697, 400, 177, 28, -47, -48, 25, 172, 393, 688, 57, 500, 17, 608, 273, 12, -175, -288, 673, -292, -183, 0, 257, 588, -7, 472, 25, 652, 353, 128, -23, -100, -103, -32, 113, 332, 625, -8, 433, -52, 537, 200, -63, -252, 633, 592, 625, -268, -87, 168, 497, -100, 377, -72, 553, 252]> : tensor<65xi16>}> : () -> tensor<65xi16>
    %9 = "tensor.empty"() : () -> tensor<i64>
    %10 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg15: i64):
      %46 = "tensor.extract"(%arg2) : (tensor<i16>) -> i16
      %47 = "arith.extsi"(%46) : (i16) -> i64
      "linalg.yield"(%47) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %11 = "tensor.empty"() : () -> tensor<16144xi64>
    %12 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg14: i64):
      %44 = "tensor.extract"(%arg3) : (tensor<i8>) -> i8
      %45 = "arith.extui"(%44) : (i8) -> i64
      "linalg.yield"(%45) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %13 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i64):
      "linalg.yield"(%3) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %14 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i64):
      "linalg.yield"(%2) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %15 = "tensor.extract"(%13) : (tensor<i64>) -> i64
    %16 = "tensor.extract"(%14) : (tensor<i64>) -> i64
    %17 = "linalg.generic"(%arg1, %11) <{indexing_maps = [#map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg10: i16, %arg11: i64):
      %37 = "tensor.extract"(%12) : (tensor<i64>) -> i64
      %38 = "arith.extsi"(%arg10) : (i16) -> i64
      %39 = "tensor.extract"(%10) : (tensor<i64>) -> i64
      %40 = "arith.subi"(%39, %38) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %41 = "arith.muli"(%40, %37) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %42 = "arith.maxsi"(%15, %41) : (i64, i64) -> i64
      %43 = "arith.minsi"(%42, %16) : (i64, i64) -> i64
      "linalg.yield"(%43) : (i64) -> ()
    }) : (tensor<16144xi16>, tensor<16144xi64>) -> tensor<16144xi64>
    %18 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %19 = "linalg.generic"(%17, %11) <{indexing_maps = [#map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg7: i64, %arg8: i64):
      %33 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %34 = "arith.cmpi"(%33, %6) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %35 = "arith.select"(%34, %33, %7) : (i1, i64, i64) -> i64
      %36 = "arith.shrsi"(%arg7, %35) : (i64, i64) -> i64
      "linalg.yield"(%36) : (i64) -> ()
    }) : (tensor<16144xi64>, tensor<16144xi64>) -> tensor<16144xi64>
    %20 = "linalg.generic"(%9) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %21 = "linalg.generic"(%17, %13) <{indexing_maps = [#map1, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg4: i64, %arg5: i64):
      %22 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %23 = "tensor.extract"(%20) : (tensor<i64>) -> i64
      %24 = "arith.andi"(%arg4, %23) : (i64, i64) -> i64
      %25 = "tensor.extract"(%19, %22) : (tensor<16144xi64>, index) -> i64
      %26 = "arith.index_cast"(%25) : (i64) -> index
      %27 = "arith.maxsi"(%26, %5) : (index, index) -> index
      %28 = "arith.minsi"(%27, %4) : (index, index) -> index
      %29 = "tensor.extract"(%8, %28) : (tensor<65xi16>, index) -> i16
      %30 = "arith.extsi"(%29) : (i16) -> i64
      %31 = "arith.addi"(%30, %24) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %32 = "arith.addi"(%31, %arg5) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%32) : (i64) -> ()
    }) : (tensor<16144xi64>, tensor<i64>) -> tensor<i64>
    "func.return"(%21) : (tensor<i64>) -> ()
  }) : () -> ()
}) : () -> ()

