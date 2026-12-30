# what the circuits of cases/nx_mlir_cases.ex and nx_board_cases.ex take in a clock: {rows, elements of a row}. The others: one row, 256 bits
%{
  {NxMatrix, :project, 3} => [parallel: {4, 8}],
  {NxMatrix, :step, 2} => [parallel: {2, 8}],
  {NxMatrix, :total, 2} => [parallel: {2, 16}],
  # so many vectors through the circuit at a time
  {NxMatrices, :product, 2} => [vectors: 4],
  {NxMatrices, :project, 3} => [parallel: {4, 8}, vectors: 4],
  {NxMatrices, :step, 2} => [parallel: {2, 8}, vectors: 3],
  {NxMatrices, :total, 2} => [parallel: {2, 16}, vectors: 2],
  # (the products of a row are those of a block)
  {NxBlocks, :blocks, 3} => [parallel: {4, 8}, vectors: 2],
  {NxPlaces, :counted, 2} => [parallel: {2, 32}, vectors: 2],
  {NxPlaces, :next, 2} => [parallel: {2, 16}, vectors: 2],
  {NxFree, :scaled, 3} => [parallel: {4, 8}]
}
