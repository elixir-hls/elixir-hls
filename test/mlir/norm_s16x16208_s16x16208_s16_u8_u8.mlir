#map = affine_map<() -> ()>
#map1 = affine_map<(d0) -> (d0)>
#map2 = affine_map<(d0) -> ()>
"builtin.module"() ({
  "func.func"() <{function_type = (tensor<8xi8>, tensor<16208xi16>, tensor<16208xi16>, tensor<i16>, tensor<i8>, tensor<i8>) -> (tensor<i16>, tensor<16208xi16>), sym_name = "main", sym_visibility = "public"}> ({
  ^bb0(%arg0: tensor<8xi8>, %arg1: tensor<16208xi16>, %arg2: tensor<16208xi16>, %arg3: tensor<i16>, %arg4: tensor<i8>, %arg5: tensor<i8>):
    %0 = "arith.constant"() <{value = 32767 : i64}> : () -> i64
    %1 = "arith.constant"() <{value = -32768 : i64}> : () -> i64
    %2 = "arith.constant"() <{value = 49 : i64}> : () -> i64
    %3 = "arith.constant"() <{value = 4095 : i64}> : () -> i64
    %4 = "arith.constant"() <{value = 65 : i64}> : () -> i64
    %5 = "arith.constant"() <{value = 1 : i64}> : () -> i64
    %6 = "arith.constant"() <{value = 0 : i8}> : () -> i8
    %7 = "arith.constant"() <{value = -9223372036854775808 : i64}> : () -> i64
    %8 = "arith.constant"() <{value = 63 : i64}> : () -> i64
    %9 = "arith.constant"() <{value = 64 : i64}> : () -> i64
    %10 = "arith.constant"() <{value = 0 : i64}> : () -> i64
    %11 = "tensor.empty"() : () -> tensor<i64>
    %12 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg45: i64):
      %147 = "tensor.extract"(%arg3) : (tensor<i16>) -> i16
      %148 = "arith.extsi"(%147) : (i16) -> i64
      "linalg.yield"(%148) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %13 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg44: i64):
      "linalg.yield"(%10) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %14 = "linalg.generic"(%arg1, %13) <{indexing_maps = [#map1, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg42: i16, %arg43: i64):
      %144 = "arith.extsi"(%arg42) : (i16) -> i64
      %145 = "arith.muli"(%144, %144) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %146 = "arith.addi"(%arg43, %145) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%146) : (i64) -> ()
    }) {linalg.memoized_indexing_maps = [#map1, #map1, #map2]} : (tensor<16208xi16>, tensor<i64>) -> tensor<i64>
    %15 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg41: i64):
      %142 = "tensor.extract"(%arg4) : (tensor<i8>) -> i8
      %143 = "arith.extui"(%142) : (i8) -> i64
      "linalg.yield"(%143) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %16 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg40: i64):
      %140 = "tensor.extract"(%arg5) : (tensor<i8>) -> i8
      %141 = "arith.extui"(%140) : (i8) -> i64
      "linalg.yield"(%141) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %17 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg39: i64):
      %135 = "tensor.extract"(%16) : (tensor<i64>) -> i64
      %136 = "tensor.extract"(%15) : (tensor<i64>) -> i64
      %137 = "arith.shli"(%136, %135) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %138 = "arith.cmpi"(%135, %9) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %139 = "arith.select"(%138, %137, %10) : (i1, i64, i64) -> i64
      "linalg.yield"(%139) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %18 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg38: i64):
      %132 = "tensor.extract"(%17) : (tensor<i64>) -> i64
      %133 = "tensor.extract"(%14) : (tensor<i64>) -> i64
      %134 = "arith.addi"(%133, %132) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%134) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %19 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg37: i64):
      "linalg.yield"(%5) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %20 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg36: i64):
      %129 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %130 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %131 = "arith.maxsi"(%130, %129) : (i64, i64) -> i64
      "linalg.yield"(%131) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %21 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg35: i64):
      %127 = "tensor.extract"(%20) : (tensor<i64>) -> i64
      %128 = "math.ctlz"(%127) : (i64) -> i64
      "linalg.yield"(%128) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %22 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg34: i64):
      "linalg.yield"(%4) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %23 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg33: i64):
      %124 = "tensor.extract"(%21) : (tensor<i64>) -> i64
      %125 = "tensor.extract"(%22) : (tensor<i64>) -> i64
      %126 = "arith.subi"(%125, %124) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%126) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %24 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg32: i64):
      %119 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %120 = "tensor.extract"(%23) : (tensor<i64>) -> i64
      %121 = "arith.cmpi"(%119, %9) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %122 = "arith.select"(%121, %119, %8) : (i1, i64, i64) -> i64
      %123 = "arith.shrsi"(%120, %122) : (i64, i64) -> i64
      "linalg.yield"(%123) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %25 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg31: i64):
      %116 = "tensor.extract"(%24) : (tensor<i64>) -> i64
      %117 = "tensor.extract"(%12) : (tensor<i64>) -> i64
      %118 = "arith.addi"(%117, %116) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%118) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %26 = "tensor.empty"() : () -> tensor<16208xi64>
    %27 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg30: i64):
      %111 = "tensor.extract"(%24) : (tensor<i64>) -> i64
      %112 = "tensor.extract"(%18) : (tensor<i64>) -> i64
      %113 = "arith.cmpi"(%111, %9) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %114 = "arith.select"(%113, %111, %8) : (i1, i64, i64) -> i64
      %115 = "arith.shrsi"(%112, %114) : (i64, i64) -> i64
      "linalg.yield"(%115) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %28 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg29: i64):
      %108 = "tensor.extract"(%27) : (tensor<i64>) -> i64
      %109 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %110 = "arith.addi"(%109, %108) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%110) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %29 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg28: i64):
      "linalg.yield"(%3) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %30 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg27: i64):
      %103 = "tensor.extract"(%29) : (tensor<i64>) -> i64
      %104 = "tensor.extract"(%28) : (tensor<i64>) -> i64
      %105 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %106 = "arith.maxsi"(%105, %104) : (i64, i64) -> i64
      %107 = "arith.minsi"(%106, %103) : (i64, i64) -> i64
      "linalg.yield"(%107) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %31 = "linalg.generic"(%arg1, %arg2, %26) <{indexing_maps = [#map1, #map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 2, 1>}> ({
    ^bb0(%arg24: i16, %arg25: i16, %arg26: i64):
      %98 = "arith.extsi"(%arg25) : (i16) -> i64
      %99 = "tensor.extract"(%30) : (tensor<i64>) -> i64
      %100 = "arith.extsi"(%arg24) : (i16) -> i64
      %101 = "arith.muli"(%100, %99) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %102 = "arith.muli"(%101, %98) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%102) : (i64) -> ()
    }) : (tensor<16208xi16>, tensor<16208xi16>, tensor<16208xi64>) -> tensor<16208xi64>
    %32 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg23: i64):
      "linalg.yield"(%7) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %33 = "linalg.generic"(%31, %32) <{indexing_maps = [#map1, #map2], iterator_types = [#linalg.iterator_type<reduction>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg21: i64, %arg22: i64):
      %94 = "arith.cmpi"(%arg21, %10) <{predicate = 5 : i64}> : (i64, i64) -> i1
      %95 = "arith.subi"(%10, %arg21) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %96 = "arith.select"(%94, %arg21, %95) : (i1, i64, i64) -> i64
      %97 = "arith.maxsi"(%96, %arg22) : (i64, i64) -> i64
      "linalg.yield"(%97) : (i64) -> ()
    }) : (tensor<16208xi64>, tensor<i64>) -> tensor<i64>
    %34 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg20: i64):
      %92 = "tensor.extract"(%33) : (tensor<i64>) -> i64
      %93 = "math.ctlz"(%92) : (i64) -> i64
      "linalg.yield"(%93) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %35 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg19: i64):
      "linalg.yield"(%2) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %36 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg18: i64):
      %89 = "tensor.extract"(%34) : (tensor<i64>) -> i64
      %90 = "tensor.extract"(%35) : (tensor<i64>) -> i64
      %91 = "arith.subi"(%90, %89) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%91) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %37 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg17: i64):
      %86 = "tensor.extract"(%13) : (tensor<i64>) -> i64
      %87 = "tensor.extract"(%36) : (tensor<i64>) -> i64
      %88 = "arith.maxsi"(%87, %86) : (i64, i64) -> i64
      "linalg.yield"(%88) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %38 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg16: i64):
      %83 = "tensor.extract"(%37) : (tensor<i64>) -> i64
      %84 = "tensor.extract"(%25) : (tensor<i64>) -> i64
      %85 = "arith.subi"(%84, %83) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%85) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %39 = "tensor.empty"() : () -> tensor<i16>
    %40 = "linalg.generic"(%39) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg15: i16):
      %81 = "tensor.extract"(%38) : (tensor<i64>) -> i64
      %82 = "arith.trunci"(%81) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%82) : (i16) -> ()
    }) : (tensor<i16>) -> tensor<i16>
    %41 = "tensor.empty"() : () -> tensor<i1>
    %42 = "linalg.generic"(%41) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg14: i1):
      %78 = "tensor.extract"(%13) : (tensor<i64>) -> i64
      %79 = "tensor.extract"(%37) : (tensor<i64>) -> i64
      %80 = "arith.cmpi"(%79, %78) <{predicate = 0 : i64}> : (i64, i64) -> i1
      "linalg.yield"(%80) : (i1) -> ()
    }) : (tensor<i1>) -> tensor<i1>
    %43 = "tensor.empty"() : () -> tensor<i8>
    %44 = "linalg.generic"(%43) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg13: i8):
      %76 = "tensor.extract"(%42) : (tensor<i1>) -> i1
      %77 = "arith.extui"(%76) : (i1) -> i8
      "linalg.yield"(%77) : (i8) -> ()
    }) : (tensor<i8>) -> tensor<i8>
    %45 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg12: i64):
      %73 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %74 = "tensor.extract"(%37) : (tensor<i64>) -> i64
      %75 = "arith.subi"(%74, %73) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      "linalg.yield"(%75) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %46 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg11: i64):
      %70 = "tensor.extract"(%13) : (tensor<i64>) -> i64
      %71 = "tensor.extract"(%45) : (tensor<i64>) -> i64
      %72 = "arith.maxsi"(%71, %70) : (i64, i64) -> i64
      "linalg.yield"(%72) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %47 = "linalg.generic"(%41) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg10: i1):
      %68 = "tensor.extract"(%44) : (tensor<i8>) -> i8
      %69 = "arith.cmpi"(%68, %6) <{predicate = 1 : i64}> : (i8, i8) -> i1
      "linalg.yield"(%69) : (i1) -> ()
    }) : (tensor<i1>) -> tensor<i1>
    %48 = "tensor.extract"(%47) : (tensor<i1>) -> i1
    %49 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg9: i64):
      "linalg.yield"(%1) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %50 = "linalg.generic"(%11) <{indexing_maps = [#map], iterator_types = [], operandSegmentSizes = array<i32: 0, 1>}> ({
    ^bb0(%arg8: i64):
      "linalg.yield"(%0) : (i64) -> ()
    }) : (tensor<i64>) -> tensor<i64>
    %51 = "tensor.extract"(%49) : (tensor<i64>) -> i64
    %52 = "tensor.extract"(%50) : (tensor<i64>) -> i64
    %53 = "tensor.empty"() : () -> tensor<16208xi16>
    %54 = "linalg.generic"(%31, %53) <{indexing_maps = [#map1, #map1], iterator_types = [#linalg.iterator_type<parallel>], operandSegmentSizes = array<i32: 1, 1>}> ({
    ^bb0(%arg6: i64, %arg7: i16):
      %55 = "tensor.extract"(%19) : (tensor<i64>) -> i64
      %56 = "tensor.extract"(%46) : (tensor<i64>) -> i64
      %57 = "arith.cmpi"(%56, %9) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %58 = "arith.select"(%57, %56, %8) : (i1, i64, i64) -> i64
      %59 = "arith.shrsi"(%arg6, %58) : (i64, i64) -> i64
      %60 = "arith.addi"(%55, %59) <{overflowFlags = #arith.overflow<none>}> : (i64, i64) -> i64
      %61 = "arith.cmpi"(%55, %9) <{predicate = 6 : i64}> : (i64, i64) -> i1
      %62 = "arith.select"(%61, %55, %8) : (i1, i64, i64) -> i64
      %63 = "arith.shrsi"(%60, %62) : (i64, i64) -> i64
      %64 = "arith.select"(%48, %arg6, %63) : (i1, i64, i64) -> i64
      %65 = "arith.maxsi"(%51, %64) : (i64, i64) -> i64
      %66 = "arith.minsi"(%65, %52) : (i64, i64) -> i64
      %67 = "arith.trunci"(%66) <{overflowFlags = #arith.overflow<none>}> : (i64) -> i16
      "linalg.yield"(%67) : (i16) -> ()
    }) : (tensor<16208xi64>, tensor<16208xi16>) -> tensor<16208xi16>
    "func.return"(%40, %54) : (tensor<i16>, tensor<16208xi16>) -> ()
  }) : () -> ()
}) : () -> ()

