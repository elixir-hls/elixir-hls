#map = affine_map<(d0) -> (d0)>
#map1 = affine_map<() -> ()>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>) -> (tensor<16208xi32>, tensor<i32>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>):
    %0 = "arith.constant"() <{value = 0 : i32}> : () -> i32
    %1 = "arith.constant"() <{value = -2147483648 : i32}> : () -> i32
    %2 = "tensor.empty"() : () -> tensor<16208xi32>
    %3 = "linalg.generic"(%arg1, %2) <{indexing_maps = [#map, #map], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg7: i16, %arg8: i32):
      %17 = "arith.extui"(%arg7) : (i16) -> i32
      %18 = "arith.muli"(%17, %17) <{overflowFlags = #arith.overflow<none>}> : (i32, i32) -> i32
      "linalg.yield"(%18) : (i32) -> ()
    }) : (tensor<16208xi16>, tensor<16208xi32>) -> tensor<16208xi32>
    %4 = "tensor.empty"() : () -> tensor<i32>
    %5 = "linalg.generic"(%4) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg6: i32):
      "linalg.yield"(%1) : (i32) -> ()
    }) : (tensor<i32>) -> tensor<i32>
    %6 = "linalg.generic"(%4) <{indexing_maps = [#map1], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg5: i32):
      "linalg.yield"(%0) : (i32) -> ()
    }) : (tensor<i32>) -> tensor<i32>
    %7:2 = "linalg.generic"(%3, %5, %6) <{indexing_maps = [#map, #map2, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 2>}> ({
    ^bb0(%arg2: i32, %arg3: i32, %arg4: i32):
      %8 = "linalg.index"() <{dim = 0 : i64}> : () -> index
      %9 = "arith.index_cast"(%8) : (index) -> i32
      %10 = "arith.cmpi"(%arg3, %arg2) <{predicate = 4 : i64}> : (i32, i32) -> i1
      %11 = "arith.maxsi"(%arg3, %arg2) : (i32, i32) -> i32
      %12 = "arith.cmpi"(%arg3, %arg2) <{predicate = 0 : i64}> : (i32, i32) -> i1
      %13 = "arith.cmpi"(%arg4, %9) <{predicate = 2 : i64}> : (i32, i32) -> i1
      %14 = "arith.andi"(%12, %13) : (i1, i1) -> i1
      %15 = "arith.ori"(%10, %14) : (i1, i1) -> i1
      %16 = "arith.select"(%15, %arg4, %9) : (i1, i32, i32) -> i32
      "linalg.yield"(%11, %16) : (i32, i32) -> ()
    }) : (tensor<16208xi32>, tensor<i32>, tensor<i32>) -> (tensor<i32>, tensor<i32>)
    "func.return"(%3, %7#1) : (tensor<16208xi32>, tensor<i32>) -> ()
  }) : () -> ()
}) : () -> ()

