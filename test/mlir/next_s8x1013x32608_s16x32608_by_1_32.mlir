#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<(d0, d1, d2, d3) -> (d0, d1, d2, d3)>
#map2 = affine_map<(d0, d1, d2, d3) -> (d1, d3)>
#map3 = affine_map<(d0, d1, d2, d3) -> (d0, d2)>
#map4 = affine_map<() -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<1013x32608xi8>, tensor<32608xi16>) -> tensor<1013xi16>, sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<1013x32608xi8>, %arg2: tensor<32608xi16>):
    %0 = "arith.constant"() <{value = 32767 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = -32768 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 7 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %5 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %6 = "tensor.empty"() : () -> tensor<1013xi64>
    %7 = "linalg.generic"(%6) <{indexing_maps = [#map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i64):
      "linalg.yield"(%5) : (i64) -> ()
    }) : (tensor<1013xi64>) -> tensor<1013xi64>
    %8 = "tensor.empty"() : () -> tensor<1013x1019x1x32xi8>
    %9 = "linalg.pack"(%arg1, %8) <{inner_dims_pos = array<i64: 0, 1>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 1, 32>}> : (tensor<1013x32608xi8>, tensor<1013x1019x1x32xi8>) -> tensor<1013x1019x1x32xi8>
    %10 = "tensor.empty"() : () -> tensor<1019x32xi16>
    %11 = "linalg.pack"(%arg2, %10) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 32>}> : (tensor<32608xi16>, tensor<1019x32xi16>) -> tensor<1019x32xi16>
    %12 = "tensor.empty"() : () -> tensor<1013x1xi64>
    %13 = "linalg.pack"(%7, %12) <{inner_dims_pos = array<i64: 0>, operandSegmentSizes = array<i32: 1, 1, 0, 0>, static_inner_tiles = array<i64: 1>}> : (tensor<1013xi64>, tensor<1013x1xi64>) -> tensor<1013x1xi64>
    %14 = "linalg.generic"(%9, %11, %13) <{indexing_maps = [#map1, #map2, #map3], iterator_types = [#linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>, #linalg.iterator_type<parallel>, #linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg8: i8, %arg9: i16, %arg10: i64):
      %31 = "arith.extsi"(%arg8) : (i8) -> i64
      %32 = "arith.extsi"(%arg9) : (i16) -> i64
      %33 = "arith.muli"(%31, %32) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %34 = "arith.addi"(%arg10, %33) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%34) : (i64) -> ()
    }) : (tensor<1013x1019x1x32xi8>, tensor<1019x32xi16>, tensor<1013x1xi64>) -> tensor<1013x1xi64>
    %15 = "linalg.unpack"(%14, %6) <{inner_dims_pos = array<i64: 0>, static_inner_tiles = array<i64: 1>}> : (tensor<1013x1xi64>, tensor<1013xi64>) -> tensor<1013xi64>
    %16 = "tensor.empty"() : () -> tensor<i64>
    %17 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg7: i64):
      "linalg.yield"(%2) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %18 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %19 = "linalg.generic"(%16) <{indexing_maps = [#map4], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg5: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %20 = "tensor.extract"(%18) : (tensor<i64>) -> i64
    %21 = "tensor.extract"(%19) : (tensor<i64>) -> i64
    %22 = "tensor.empty"() : () -> tensor<1013xi16>
    %23 = "linalg.generic"(%15, %22) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg3: i64, %arg4: i16):
      %24 = "tensor.extract"(%17) : (tensor<i64>) -> i64
      %25 = "arith.cmpi"(%24, %3) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %26 = "arith.select"(%25, %24, %4) : (i1, i64, i64) -> i64
      %27 = "arith.shrsi"(%arg3, %26) : (i64, i64) -> i64
      %28 = "arith.maxsi"(%20, %27) : (i64, i64) -> i64
      %29 = "arith.minsi"(%28, %21) : (i64, i64) -> i64
      %30 = "arith.trunci"(%29) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%30) : (i16) -> ()
    }) : (tensor<1013xi64>, tensor<1013xi16>) -> tensor<1013xi16>
    "func.return"(%23) : (tensor<1013xi16>) -> ()
  }) : () -> ()
}) : () -> ()

