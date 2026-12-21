const std = @import("std");
const calc = @import("maths/calc.zig");
const prob = @import("maths/prob.zig");
const vol = @import("maths/volume.zig");
const index = @import("index.zig");
const para = @import("parallel.zig");
const test_utils = @import("test_utils.zig");
const math = std.math;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const AtomicRangeIter = para.AtomicRangeIter;
const Vec2f = calc.Vec2f;
const Ball2f = vol.Ball2f;
const Box2f = vol.Box2f;

/// A data structure that stores volumes + client IDs within an indexed region.
/// Uses a recursive indexer to build hierachies of bounding volumes above leaf nodes.
pub fn SquareTree(
    comptime IndexerType: type, // Indexer used to structure tree.
    comptime VolumeType: type, // Type of volumes stored in leaf nodes.
    comptime ClientIdType: type, // Caller-chosen ID type.
) type {
    return struct {
        indexer: Indexer,
        bounds_valid: bool = false,
        max_async_workers: u16,
        max_half_extent: Vec2f = @splat(0),
        num_volumes: usize = 0,
        node_bvs: [depth][]Box2f,
        leaf_ids: []ClientId,
        leaf_vols: []Volume,
        leaf_starts: []StartIndex, // leaf i owns leaf_vols[starts[i]..starts[i + 1]]
        staged_ids: []ClientId, // client IDs in insertion order
        staged_vols: []Volume, // volumes in insertion order
        staged_indexes: []CurveIndex, // leaf indexes in insertion order
        bucket_order: []StartIndex, // staged positions grouped by bucket (used by buildParallel)
        scratch_buf: []CurveIndex, // heap-allocated memory mutated in query methods

        pub const Error = error{
            InputLengthMismatch,
            BufferCapacityExceeded,
            CannotRelocateOccupiedTree,
            CapacityTooLarge,
            LeafCapacityExceeded,
            TreeCapacityExceeded,
            TreeNotBuilt,
        };
        pub const ClientId = ClientIdType;
        pub const CurveIndex = IndexerType.CurveIndex;
        pub const Indexer = IndexerType;
        pub const Neighbour = struct { id: ClientId, dist: f32 };
        pub const Volume = VolumeType;
        pub const compressed = Indexer.top_levels > 1;
        pub const depth = Indexer.depth;
        pub const nodes_in_level = Indexer.nodes_in_level;
        pub const num_leaves = Indexer.num_leaves;
        const DataIndex = u16; // Used to index volumes within leaf nodes.
        const StartIndex = u24; // Offset into leaf_vols/leaf_ids
        const VolIndex = struct { leaf: CurveIndex, offset: DataIndex }; // locates a stored volume
        const max_ring_size: usize = 4 * math.sqrt(num_leaves); // limits neighbourhood query growth
        // buildParallel splits leaves into equal-sized buckets that can be sorted independently.
        const num_buckets = @min(num_leaves, max_sort_buckets);
        const leaves_per_bucket = num_leaves / num_buckets;
        const bucket_shift = math.log2(leaves_per_bucket);
        const BucketOffsets = [num_buckets]StartIndex;

        // Tunable params below: current config tested on Ryzen 9700X
        const max_sort_buckets = 256; // must be a power of two
        const max_sort_workers = 16;
        const min_build_cost_per_worker = 2048; // measured in volumes
        const min_parallel_build_cost = 16_384; // cheaper trees are built serially
        const leaves_per_vol_cost = 4; // number of leaves that cost as much to build as a volume
        const query_part_sizer: para.PartitionSizer = .{
            .min_tasks_per_part = 4,
            .min_parts_per_worker = 1,
            .max_parts_per_worker = 32,
        };
        const query_worker_buf_bytes = 16 * 1024; // stack-allocated bytes for each worker
        const query_worker_buf_pair_len = query_worker_buf_bytes / @sizeOf([2]ClientId);
        const Self = @This();

        pub fn init(
            allocator: Allocator,
            bound_1: Vec2f, // a corner of the space to be covered
            bound_2: Vec2f, // the opposite corner of the space
            max_capacity: u32, // bounds the (heap-allocated) memory for storing volumes
            max_async_workers: u16, // limits the number of workers (0 defaults to cpu_count - 1)
        ) !Self {
            if (max_capacity > math.maxInt(StartIndex)) {
                return Error.CapacityTooLarge;
            }
            const indexer = try Indexer.init(bound_1, bound_2);
            var node_bvs: [depth][]Box2f = undefined;
            var levels_allocated: usize = 0;
            errdefer for (node_bvs[0..levels_allocated]) |s| allocator.free(s);
            inline for (0..depth) |lvl| {
                node_bvs[lvl] = try allocator.alloc(Box2f, nodes_in_level[lvl]);
                levels_allocated += 1;
            }

            const leaf_vols = try allocator.alloc(Volume, max_capacity);
            errdefer allocator.free(leaf_vols);
            const leaf_ids = try allocator.alloc(ClientId, max_capacity);
            errdefer allocator.free(leaf_ids);
            const leaf_starts = try allocator.alloc(StartIndex, num_leaves + 1);
            errdefer allocator.free(leaf_starts);
            @memset(leaf_starts, 0);

            const staged_vols = try allocator.alloc(Volume, max_capacity);
            errdefer allocator.free(staged_vols);
            const staged_ids = try allocator.alloc(ClientId, max_capacity);
            errdefer allocator.free(staged_ids);
            const staged_indexes = try allocator.alloc(CurveIndex, max_capacity);
            errdefer allocator.free(staged_indexes);

            const bucket_order = try allocator.alloc(StartIndex, max_capacity);
            errdefer allocator.free(bucket_order);

            // scratch buffer scales with number of workers (will be divided in parallel methods)
            const cpus: u16 = @truncate(@max(1, (try std.Thread.getCpuCount()) -| 1));
            const max_workers = if (max_async_workers > 0) @min(max_async_workers, cpus) else cpus;
            const scratch = try allocator.alloc(CurveIndex, 2 * max_workers * num_leaves);
            errdefer allocator.free(scratch);

            return Self{
                .indexer = indexer,
                .max_async_workers = max_workers,
                .node_bvs = node_bvs,
                .leaf_ids = leaf_ids,
                .leaf_vols = leaf_vols,
                .leaf_starts = leaf_starts,
                .staged_ids = staged_ids,
                .staged_vols = staged_vols,
                .staged_indexes = staged_indexes,
                .bucket_order = bucket_order,
                .scratch_buf = scratch,
            };
        }

        pub fn deinit(self: *Self, allocator: Allocator) void {
            for (self.node_bvs) |v| allocator.free(v);
            allocator.free(self.scratch_buf);
            allocator.free(self.bucket_order);
            allocator.free(self.staged_indexes);
            allocator.free(self.staged_ids);
            allocator.free(self.staged_vols);
            allocator.free(self.leaf_starts);
            allocator.free(self.leaf_ids);
            allocator.free(self.leaf_vols);
        }

        /// Adds volumes to the grid and stores their associated client ids (order must match).
        /// The volumes are staged: call `build` before querying.
        pub fn add(
            self: *Self,
            vols: []const Volume,
            client_ids: []const ClientId,
        ) Error!void {
            const n = self.num_volumes;
            if (n + vols.len > self.staged_vols.len) return Error.TreeCapacityExceeded;
            if (vols.len != client_ids.len) return Error.InputLengthMismatch;
            @memcpy(self.staged_vols[n..][0..vols.len], vols);
            @memcpy(self.staged_ids[n..][0..client_ids.len], client_ids);
            self.num_volumes += vols.len;
            self.bounds_valid = false;
        }

        /// Sorts staged volumes into their final positions, then updates all nodes' BVs.
        /// Single-threaded but not thread-safe.
        pub fn build(self: *Self) !void {
            self.max_half_extent = self.indexStagedVolumes(0, self.num_volumes);
            try self.countSortStagedVolumes();
            self.updateLeafBvs(0, num_leaves, self.leaf_starts[num_leaves]);
            var lvl: u4 = depth - 1;
            while (lvl > 0) {
                lvl -= 1;
                self.updateLevelBvs(lvl, 0, nodes_in_level[lvl]);
            }
            self.bounds_valid = true;
        }

        /// Sorts staged volumes into their final positions, then updates all nodes' BVs.
        /// Produces exactly the same tree as `build`.
        /// Does work in parallel if the io implementation supports it; not thread-safe.
        pub fn buildParallel(self: *Self, io: Io) !void {
            const num_vols = self.num_volumes;
            const max_workers = @min(max_sort_workers, self.max_async_workers);
            const cost = num_vols + num_leaves / leaves_per_vol_cost;
            const workers = @min(max_workers, cost / min_build_cost_per_worker);
            if (cost < min_parallel_build_cost or workers < 2) return self.build();
            var group: Io.Group = .init;
            errdefer group.cancel(io);

            // index volumes and count how many each worker's range adds to each bucket
            var worker_offsets: [max_sort_workers]BucketOffsets = undefined;
            var worker_mhes: [max_sort_workers]Vec2f = undefined;
            for (0..workers) |i| {
                const start = num_vols * i / workers;
                const end = num_vols * (i + 1) / workers;
                const args = .{ self, start, end, &worker_offsets[i], &worker_mhes[i] };
                group.async(io, indexAndCountBuckets, args);
            }
            try group.await(io);
            var mhe: Vec2f = @splat(0);
            for (worker_mhes[0..workers]) |worker_mhe| mhe = @max(mhe, worker_mhe);
            self.max_half_extent = mhe;

            // convert counts to offsets; ordering by bucket, then worker keeps the sort stable
            var bucket_starts: [num_buckets + 1]StartIndex = undefined;
            var offset: StartIndex = 0;
            for (0..num_buckets) |bucket| {
                bucket_starts[bucket] = offset;
                for (worker_offsets[0..workers]) |*offsets| {
                    const count = offsets[bucket];
                    offsets[bucket] = offset;
                    offset += count;
                }
            }
            bucket_starts[num_buckets] = offset;

            // group staged positions by bucket
            for (0..workers) |i| {
                const start = num_vols * i / workers;
                const end = num_vols * (i + 1) / workers;
                group.async(io, scatterToBuckets, .{ self, start, end, &worker_offsets[i] });
            }
            try group.await(io);

            // sort each bucket's volumes by leaf, and build the BVs that lie entirely within it
            var bucket_iter = AtomicRangeIter.init(0, num_buckets, num_buckets);
            var leaf_overflow: std.atomic.Value(bool) = .init(false);
            for (0..workers) |_| {
                const args = .{ self, &bucket_iter, &bucket_starts, &leaf_overflow };
                group.async(io, buildBucketsWorker, args);
            }
            try group.await(io);
            self.leaf_starts[num_leaves] = offset;
            if (leaf_overflow.load(.monotonic)) return Error.LeafCapacityExceeded;

            // build upper levels' bounding volumes serially
            var lvl: u4 = depth - 1;
            while (lvl > 0) {
                lvl -= 1;
                if (nodes_in_level[lvl] < num_buckets) {
                    self.updateLevelBvs(lvl, 0, nodes_in_level[lvl]);
                }
            }
            self.bounds_valid = true;
        }

        // Indexes a range of staged volumes and returns their max half extent (if compressed)
        fn indexStagedVolumes(self: *Self, start: usize, end: usize) Vec2f {
            var mhe: Vec2f = @splat(0);
            for (self.staged_vols[start..end], self.staged_indexes[start..end]) |v, *leaf_index| {
                leaf_index.* = self.indexer.getLeafIndexForPoint(v.getCentre());
                if (compressed) {
                    const bb = v.getBoundingBox();
                    const he = calc.scaledVec(0.5, @as(Vec2f, bb.max) - @as(Vec2f, bb.min));
                    mhe = @max(mhe, he);
                }
            }
            return mhe;
        }

        /// Indexes a range of staged volumes and counts how many belong to each bucket.
        fn indexAndCountBuckets(
            self: *Self,
            start: usize,
            end: usize,
            bucket_counts: *BucketOffsets,
            max_half_ext: *Vec2f,
        ) void {
            max_half_ext.* = self.indexStagedVolumes(start, end);
            var counts: BucketOffsets = @splat(0);
            for (self.staged_indexes[start..end]) |i| counts[i >> bucket_shift] += 1;
            bucket_counts.* = counts;
        }

        /// Writes the positions of a range of staged volumes to their buckets in bucket_order.
        fn scatterToBuckets(
            self: *Self,
            start: usize,
            end: usize,
            bucket_offsets: *const BucketOffsets,
        ) void {
            var cursors = bucket_offsets.*;
            for (self.staged_indexes[start..end], start..) |leaf_index, i| {
                const cursor = &cursors[leaf_index >> bucket_shift];
                self.bucket_order[cursor.*] = @intCast(i);
                cursor.* += 1;
            }
        }

        /// Counting-sorts the volumes in each bucket by leaf, then updates the bucket's BVs.
        fn buildBucketsWorker(
            self: *Self,
            bucket_iter: *AtomicRangeIter,
            bucket_starts: *const [num_buckets + 1]StartIndex,
            leaf_overflow: *std.atomic.Value(bool),
        ) void {
            while (bucket_iter.next()) |range| {
                for (range.start..range.end) |bucket| {
                    const order = self.bucket_order[bucket_starts[bucket]..bucket_starts[bucket + 1]];
                    const first_leaf = bucket * leaves_per_bucket;
                    var cursors: [leaves_per_bucket]StartIndex = @splat(0);
                    for (order) |i| cursors[self.staged_indexes[i] - first_leaf] += 1;
                    var offset = bucket_starts[bucket];
                    for (&cursors, self.leaf_starts[first_leaf..][0..leaves_per_bucket]) |*cursor, *start| {
                        const count = cursor.*;
                        if (count > math.maxInt(DataIndex)) leaf_overflow.store(true, .monotonic);
                        start.* = offset;
                        cursor.* = offset;
                        offset += count;
                    }
                    for (order) |i| {
                        const cursor = &cursors[self.staged_indexes[i] - first_leaf];
                        self.leaf_vols[cursor.*] = self.staged_vols[i];
                        self.leaf_ids[cursor.*] = self.staged_ids[i];
                        cursor.* += 1;
                    }
                    // NOTE: the next bucket's worker sets the end of this bucket's last leaf, so
                    // it can't be read from leaf_starts here.
                    self.updateLeafBvs(first_leaf, leaves_per_bucket, bucket_starts[bucket + 1]);
                    var lvl: u4 = depth - 1;
                    while (lvl > 0) {
                        lvl -= 1;
                        if (nodes_in_level[lvl] < num_buckets) break;
                        const nodes_per_bucket = nodes_in_level[lvl] / num_buckets;
                        self.updateLevelBvs(lvl, bucket * nodes_per_bucket, nodes_per_bucket);
                    }
                }
            }
        }

        /// counts, sorts, and stores staged volumes into leaf_vols in leaf_starts.
        fn countSortStagedVolumes(self: *Self) Error!void {
            const num_vols = self.num_volumes;
            if (comptime num_leaves < 65_536) { // small tree: store counts in temp stack array
                var leaf_counts: [num_leaves]DataIndex = undefined;
                @memset(&leaf_counts, 0);
                for (self.staged_indexes[0..num_vols]) |i| {
                    const data_index = leaf_counts[i];
                    if (data_index == math.maxInt(DataIndex)) return Error.LeafCapacityExceeded;
                    leaf_counts[i] = data_index + 1;
                }
                self.leaf_starts[0] = 0;
                var offset: StartIndex = 0;
                for (leaf_counts, 1..) |count, i| {
                    self.leaf_starts[i] = offset;
                    offset += count;
                }
            } else { // large tree: store counts in self.leaf_starts before offset pass
                @memset(self.leaf_starts, 0);
                for (self.staged_indexes[0..num_vols]) |i| {
                    const count = self.leaf_starts[@as(usize, i) + 1];
                    if (count == math.maxInt(DataIndex)) return Error.LeafCapacityExceeded;
                    self.leaf_starts[@as(usize, i) + 1] = count + 1;
                }
                self.leaf_starts[0] = 0;
                var offset: StartIndex = 0;
                for (0..self.leaf_starts.len) |i| {
                    const prev_count = self.leaf_starts[i];
                    self.leaf_starts[i] = offset;
                    offset += prev_count;
                }
            }
            // scatter staged vols + ids to their final position
            for (
                self.staged_vols[0..num_vols],
                self.staged_ids[0..num_vols],
                self.staged_indexes[0..num_vols],
            ) |v, id, leaf_index| {
                const cursor = &self.leaf_starts[@as(usize, leaf_index) + 1];
                self.leaf_vols[cursor.*] = v;
                self.leaf_ids[cursor.*] = id;
                cursor.* += 1;
            }
        }

        /// Fits BVs around the volumes in count leaves, given where the last leaf's volumes end.
        fn updateLeafBvs(self: *const Self, first: usize, count: usize, vols_end: StartIndex) void {
            var start = self.leaf_starts[first];
            for (self.node_bvs[depth - 1][first..][0..count], 1..) |*bv, i| {
                const end = if (i < count) self.leaf_starts[first + i] else vols_end;
                var box = vol.empty_box;
                for (self.leaf_vols[start..end]) |v| box = vol.getBoundingBox(box, v);
                bv.* = box;
                start = end;
            }
        }

        /// Fits BVs around children for count nodes on lvl (starting at first).
        fn updateLevelBvs(self: *const Self, lvl: u4, first: usize, count: usize) void {
            const child_bvs = self.node_bvs[lvl + 1];
            for (self.node_bvs[lvl][first..][0..count], first..) |*bv, j| {
                var box = vol.empty_box;
                const first_child = Indexer.getFirstChild(@truncate(j));
                for (child_bvs[first_child..][0..Indexer.num_children]) |c| {
                    box = vol.getBoundingBox(box, c);
                }
                bv.* = box;
            }
        }

        /// Removes all volumes stored in leaf-nodes of the grid.
        pub fn clear(self: *Self) void {
            self.bounds_valid = false;
            self.max_half_extent = @splat(0);
            self.num_volumes = 0;
        }

        /// Diagnostic: the largest number of volumes staged in any single leaf.
        pub fn getMaxLeafOccupancy(self: *const Self) !StartIndex {
            if (!self.bounds_valid) return Error.TreeNotBuilt;
            var max_count: StartIndex = 0;
            for (1..self.leaf_starts.len) |i| {
                const count = self.leaf_starts[i] - self.leaf_starts[i - 1];
                max_count = @max(max_count, count);
            }
            return max_count;
        }

        /// Gets the total number of volumes stored under a node in this tree's hierarchy.
        /// Counts the volumes stored under all successors' leaves.
        pub fn getOccupancyUnderNode(self: *const Self, lvl: u4, node: CurveIndex) !usize {
            if (!self.bounds_valid) return Error.TreeNotBuilt;
            std.debug.assert(lvl < depth);
            const succ_start = Indexer.getFirstLeafSuccessor(@truncate(lvl), node);
            const succ_end: usize = succ_start + Indexer.getNumberLeafSuccessors(@truncate(lvl));
            return self.leaf_starts[succ_end] - self.leaf_starts[succ_start];
        }

        /// Relocates the tree to a new position.
        /// Tree must be empty: call `clear` first.
        pub fn relocate(self: *Self, new_min: Vec2f, new_max: Vec2f) !void {
            if (self.num_volumes > 0) return error.CannotRelocateOccupiedTree;
            self.indexer = try Indexer.init(new_min, new_max);
            self.bounds_valid = false;
        }

        /// Returns id pairs for stored volumes that overlap with the provided query volumes.
        /// Requires `build` to have been called  since the last volume was added.
        /// Single-threaded (no io dependency) but not thread-safe (writes to scratch bufs).
        pub fn findExtOverlaps(
            self: *Self,
            overlap_buf: [][2]ClientId,
            query_ids: []const ClientId,
            query_vols: anytype,
        ) Error![][2]ClientId {
            if (query_ids.len != query_vols.len) return error.InputLengthMismatch;
            if (!self.bounds_valid) return error.TreeNotBuilt;
            var range_iter = AtomicRangeIter.init(0, query_ids.len, 1);
            var shared_buf = para.SharedBuffer([2]ClientId).init(overlap_buf);
            self.findExtOverlapsWorker(
                self.scratch_buf[0 .. self.scratch_buf.len / 2],
                self.scratch_buf[self.scratch_buf.len / 2 ..],
                &range_iter,
                &shared_buf,
                query_ids,
                query_vols,
            );
            return shared_buf.getItems();
        }

        /// Returns id pairs for stored volumes that overlap with the provided query volumes.
        /// Requires `build` to have been called  since the last volume was added.
        /// Does work in parallel if the io implementation supports it; not thread-safe.
        pub fn findExtOverlapsParallel(
            self: *Self,
            io: Io,
            overlap_buf: [][2]ClientId,
            query_ids: []const ClientId,
            query_vols: anytype,
        ) ![][2]ClientId {
            if (query_ids.len != query_vols.len) return error.InputLengthMismatch;
            if (!self.bounds_valid) return error.TreeNotBuilt;
            if (query_ids.len == 0) return overlap_buf[0..0];
            // NOTE: async rejects anytype and comptime params, so the worker needs a concrete wrapper.
            const Worker = struct {
                fn run(
                    tree: *const Self,
                    scratch_a: []CurveIndex,
                    scratch_b: []CurveIndex,
                    range_iter: *AtomicRangeIter,
                    shared_buf: *para.SharedBuffer([2]ClientId),
                    ids: []const ClientId,
                    vols: @TypeOf(query_vols),
                ) void {
                    tree.findExtOverlapsWorker(scratch_a, scratch_b, range_iter, shared_buf, ids, vols);
                }
            };
            const num_parts = query_part_sizer.getParts(query_ids.len, self.max_async_workers);
            const num_workers = query_part_sizer.getWorkers(num_parts, self.max_async_workers);
            var range_iter = AtomicRangeIter.init(0, query_ids.len, num_parts);
            var shared_buf = para.SharedBuffer([2]ClientId).init(overlap_buf);
            var group: Io.Group = .init;
            errdefer group.cancel(io);
            for (0..num_workers) |i| {
                const a_start = i * num_leaves;
                const b_start = i * num_leaves + self.scratch_buf.len / 2;
                group.async(io, Worker.run, .{
                    self,
                    self.scratch_buf[a_start..][0..num_leaves],
                    self.scratch_buf[b_start..][0..num_leaves],
                    &range_iter,
                    &shared_buf,
                    query_ids,
                    query_vols,
                });
            }
            try group.await(io);
            return shared_buf.getItems();
        }

        /// Returns id pairs for stored volumes that overlap with the provided query volume.
        /// Requires `build` to have been called since the last volume was added.
        /// Single-threaded (no io dependency) but not thread-safe (writes to scratch bufs).
        pub fn findExtOverlapsSingle(
            self: *Self,
            overlap_buf: [][2]ClientId,
            query_id: ClientId,
            query_vol: anytype,
        ) Error![][2]ClientId {
            const query_ids = [_]ClientId{query_id};
            const query_vols = [_]@TypeOf(query_vol){query_vol};
            return self.findExtOverlaps(overlap_buf, &query_ids, &query_vols);
        }

        fn findExtOverlapsWorker(
            self: *const Self,
            scratch_a: []CurveIndex,
            scratch_b: []CurveIndex,
            range_iter: *AtomicRangeIter,
            shared_buf: *para.SharedBuffer([2]ClientId),
            query_ids: []const ClientId,
            query_vols: anytype,
        ) void {
            var pair_buf: [query_worker_buf_pair_len][2]ClientId = undefined;
            var work_list = std.ArrayList([2]ClientId).initBuffer(&pair_buf);
            while (range_iter.next()) |range| {
                for (query_ids[range.start..range.end], query_vols[range.start..range.end]) |id, v| {
                    self.findOverlapsBfs(shared_buf, &work_list, scratch_a, scratch_b, id, v, 0, 0);
                }
            }
            shared_buf.appendSlice(work_list.items); // publish whatever is left staged
        }

        /// Returns ids for every pair of stored volumes that overlap with each other.
        /// Requires `build` to have been called since the last volume was added.
        /// Single-threaded (no io dependency) but not thread-safe (writes to scratch bufs).
        pub fn findSelfOverlaps(self: *Self, overlap_buf: [][2]ClientId) Error![][2]ClientId {
            if (!self.bounds_valid) return error.TreeNotBuilt;
            var range_iter = AtomicRangeIter.init(0, self.num_volumes, 1);
            var shared_buf = para.SharedBuffer([2]ClientId).init(overlap_buf);
            self.findSelfOverlapWorker(
                self.scratch_buf[0 .. self.scratch_buf.len / 2],
                self.scratch_buf[self.scratch_buf.len / 2 ..],
                &range_iter,
                &shared_buf,
            );
            return shared_buf.getItems();
        }

        /// Returns ids for every pair of stored volumes that overlap with each other.
        /// Requires `build` to have been called since the last volume was added.
        /// Does work in parallel if the io implementation supports it; not thread-safe.
        pub fn findSelfOverlapsParallel(
            self: *Self,
            io: Io,
            overlap_buf: [][2]ClientId,
        ) ![][2]ClientId {
            if (!self.bounds_valid) return error.TreeNotBuilt;
            const num_volumes = self.num_volumes;
            if (num_volumes == 0) return overlap_buf[0..0];
            const num_parts = query_part_sizer.getParts(num_volumes, self.max_async_workers);
            const num_workers = query_part_sizer.getWorkers(num_parts, self.max_async_workers);
            var range_iter = AtomicRangeIter.init(0, num_volumes, num_parts);
            var shared_buf = para.SharedBuffer([2]ClientId).init(overlap_buf);
            var group: Io.Group = .init;
            errdefer group.cancel(io);
            for (0..num_workers) |i| {
                const a_start = i * num_leaves;
                const b_start = i * num_leaves + self.scratch_buf.len / 2;
                group.async(io, findSelfOverlapWorker, .{
                    self,
                    self.scratch_buf[a_start..][0..num_leaves],
                    self.scratch_buf[b_start..][0..num_leaves],
                    &range_iter,
                    &shared_buf,
                });
            }
            try group.await(io);
            return shared_buf.getItems();
        }

        fn findSelfOverlapWorker(
            self: *const Self,
            scratch_a: []CurveIndex,
            scratch_b: []CurveIndex,
            range_iter: *AtomicRangeIter,
            shared_buf: *para.SharedBuffer([2]ClientId),
        ) void {
            // results copied to a small buffer on the stack and flushed to the shared buffer as needed
            var work_buf: [query_worker_buf_pair_len][2]ClientId = undefined;
            var work_list = std.ArrayList([2]ClientId).initBuffer(&work_buf);
            while (range_iter.next()) |range| {
                if (range.start >= range.end) continue;
                var leaf_cursor = self.flatIndexToLeafIndex(range.start);
                for (range.start..range.end) |i| {
                    const vol_index = self.nextVolIndex(&leaf_cursor, i);
                    self.findOverlapsBfs(
                        shared_buf,
                        &work_list,
                        scratch_a,
                        scratch_b,
                        self.leaf_ids[i],
                        self.leaf_vols[i],
                        vol_index.leaf,
                        vol_index.offset + 1,
                    );
                }
            }
            shared_buf.appendSlice(work_list.items);
        }

        /// Performs a BFS for stored volumes that overlap with the provided query volume.
        fn findOverlapsBfs(
            self: *const Self,
            shared_buf: *para.SharedBuffer([2]ClientId),
            work_list: *std.ArrayList([2]ClientId),
            slice_a: []CurveIndex,
            slice_b: []CurveIndex,
            query_id: ClientId,
            query_vol: anytype,
            start_leaf: CurveIndex,
            start_vol_index: DataIndex,
        ) void {
            // search through higher-level nodes first
            const query_aabb: Box2f = query_vol.getBoundingBox();
            var search_list = std.ArrayList(CurveIndex).initBuffer(slice_a);
            if (compressed) { // check the neighbouring level 0 nodes only
                const n_box: Box2f = .{
                    .min = query_aabb.min - self.max_half_extent,
                    .max = query_aabb.max + self.max_half_extent,
                };
                self.indexer.getTopLevelIndexesForBox(&search_list, n_box, start_leaf);
            } else { // check all level 0 nodes
                const pred_0 = Indexer.getLeafPredecessor(start_leaf, 0);
                for (pred_0..nodes_in_level[0]) |k| search_list.appendAssumeCapacity(@intCast(k));
            }
            var next_list = std.ArrayList(CurveIndex).initBuffer(slice_b);
            for (0..depth - 1) |lvl| {
                const pred_next: usize = Indexer.getLeafPredecessor(start_leaf, @truncate(lvl + 1));
                for (search_list.items) |i| {
                    const node_vol = self.node_bvs[lvl][i];
                    if (!vol.checkVolumesOverlap(query_aabb, node_vol)) continue;
                    const first_child: usize = Indexer.getFirstChild(i);
                    const start = @max(pred_next, first_child);
                    const end = first_child + Indexer.num_children;
                    for (start..end) |k| next_list.appendAssumeCapacity(@intCast(k));
                }
                // Swap the buffers
                const tmp = search_list;
                search_list = next_list;
                next_list = tmp;
                next_list.clearRetainingCapacity();
            }
            // check the surviving leaf nodes for overlaps
            for (search_list.items) |i| {
                const leaf_vol = self.node_bvs[depth - 1][i];
                if (!vol.checkVolumesOverlap(query_aabb, leaf_vol)) continue;
                const items = self.getLeafVolumes(i);
                const ids = self.getLeafIds(i);
                const start = if (i == start_leaf) start_vol_index else 0;
                for (items[start..], ids[start..]) |stored_vol, id| {
                    if (!vol.checkVolumesOverlap(query_vol, stored_vol)) continue;
                    if (work_list.items.len == query_worker_buf_pair_len) { // publish a full batch
                        shared_buf.appendSlice(work_list.items);
                        work_list.clearRetainingCapacity();
                    }
                    work_list.appendAssumeCapacity(.{ query_id, id });
                }
            }
        }

        /// Finds stored volumes nearest to each query point, nearest-first.
        /// Search stops when k volumes are found, or there are no more candidates within `max_dist`.
        /// Requires `build` to have been called since the last volume was added.
        pub fn findNeighbours(
            self: *const Self,
            bufs: [][]Neighbour,
            points: []const Vec2f,
            excl_ids: []const ?ClientId,
            k: u16,
            max_dist: f32,
        ) Error![][]Neighbour {
            if (bufs.len != points.len or bufs.len != excl_ids.len) return Error.InputLengthMismatch;
            if (!self.bounds_valid) return Error.TreeNotBuilt;
            for (bufs) |buf| if (k > buf.len) return Error.BufferCapacityExceeded;
            var range_iter = AtomicRangeIter.init(0, bufs.len, 1);
            self.findNeighboursWorker(bufs, points, excl_ids, k, max_dist, &range_iter);
            return bufs;
        }

        /// Finds stored volumes nearest to the query point, nearest-first.
        /// Search stops when k volumes are found, or there are no more candidates within `max_dist`.
        /// Requires `build` to have been called since the last volume was added.
        /// Does work in parallel if the io implementation supports it; thread-safe.
        pub fn findNeighboursParallel(
            self: *const Self,
            io: Io,
            bufs: [][]Neighbour,
            points: []const Vec2f,
            excl_ids: []const ?ClientId,
            k: u16,
            max_dist: f32,
        ) ![][]Neighbour {
            if (bufs.len != points.len or bufs.len != excl_ids.len) return Error.InputLengthMismatch;
            if (!self.bounds_valid) return Error.TreeNotBuilt;
            for (bufs) |buf| if (k > buf.len) return Error.BufferCapacityExceeded;
            if (bufs.len == 0) return bufs;
            const num_parts = query_part_sizer.getParts(bufs.len, self.max_async_workers);
            const num_workers = query_part_sizer.getWorkers(num_parts, self.max_async_workers);
            var range_iter = AtomicRangeIter.init(0, bufs.len, num_parts);
            var group: Io.Group = .init;
            errdefer group.cancel(io);
            for (0..num_workers) |_| {
                const args = .{ self, bufs, points, excl_ids, k, max_dist, &range_iter };
                group.async(io, findNeighboursWorker, args);
            }
            try group.await(io);
            return bufs;
        }

        /// Finds stored volumes nearest to a single query point, nearest-first.
        /// Search stops when k volumes are found, or there are no more candidates within `max_dist`.
        /// Requires `build` to have been called since the last volume was added.
        pub fn findNeighboursSingle(
            self: *const Self,
            buf: []Neighbour,
            point: Vec2f,
            excl_id: ?ClientId,
            k: u16,
            max_dist: f32,
        ) Error![]Neighbour {
            if (!self.bounds_valid) return error.TreeNotBuilt;
            return self.neighboursForPoint(buf, point, excl_id, k, max_dist);
        }

        fn findNeighboursWorker(
            self: *const Self,
            bufs: [][]Neighbour,
            points: []const Vec2f,
            excl_ids: []const ?ClientId,
            k: u16,
            max_dist: f32,
            range_iter: *AtomicRangeIter,
        ) void {
            while (range_iter.next()) |range| {
                for (range.start..range.end) |i| {
                    bufs[i] = self.neighboursForPoint(
                        bufs[i],
                        points[i],
                        excl_ids[i],
                        k,
                        max_dist,
                    ) catch unreachable;
                }
            }
        }

        /// Finds the nearest neighbours for a single point; skips bounds check.
        fn neighboursForPoint(
            self: *const Self,
            buf: []Neighbour,
            point: Vec2f,
            exclude_id: ?ClientId,
            k: u16,
            max_dist: f32,
        ) Error![]Neighbour {
            if (k > buf.len) return Error.BufferCapacityExceeded;
            const leaf_index = self.indexer.getLeafIndexForPoint(point);
            var furthest_dist: f32 = 0;
            var next_min_dist: f32 = 0;
            var len: usize = 0;
            var iter: u8 = 0;
            var scratch_buf: [max_ring_size]CurveIndex = undefined;
            while (next_min_dist < max_dist and (len < k or next_min_dist < furthest_dist)) {
                const leaves = Indexer.getLeafCellNeighbours(&scratch_buf, leaf_index, iter);
                for (leaves) |i| {
                    const vols = self.getLeafVolumes(i);
                    for (vols, self.getLeafIds(i)) |v, client_id| {
                        if (exclude_id == client_id) continue;
                        const dist_squared = calc.squaredSum(v.getCentre() - point);
                        const threshold = if (len < k) max_dist else furthest_dist;
                        if (dist_squared >= threshold * threshold) continue;
                        const dist = @sqrt(dist_squared);
                        const n_info = Neighbour{ .id = client_id, .dist = dist };
                        var pos = if (len < k) len else k -| 1;
                        while (pos > 0 and buf[pos - 1].dist > dist) : (pos -= 1) {
                            buf[pos] = buf[pos - 1];
                        }
                        buf[pos] = n_info;
                        if (len < k) len += 1;
                        furthest_dist = buf[len - 1].dist;
                    }
                }
                if (iter == Indexer.coord_max) break;
                next_min_dist = calc.asf32(iter) * self.indexer.cell_size;
                iter += 1;
            }
            return buf[0..len];
        }

        /// Gets the client ids stored in the specified leaf node in insertion order.
        fn getLeafIds(self: *const Self, leaf_num: CurveIndex) []const ClientId {
            const start = self.leaf_starts[leaf_num];
            const end = self.leaf_starts[@as(usize, leaf_num) + 1];
            return self.leaf_ids[start..end];
        }

        /// Gets the volumes stored in the specified leaf node in insertion order.
        fn getLeafVolumes(self: *const Self, leaf_num: CurveIndex) []const Volume {
            const start = self.leaf_starts[leaf_num];
            const end = self.leaf_starts[@as(usize, leaf_num) + 1];
            return self.leaf_vols[start..end];
        }

        /// Does a binary search to find the leaf associated with a flat index (for leaf_vols).
        fn flatIndexToLeafIndex(self: *const Self, data_index: usize) CurveIndex {
            var lo: usize = 0;
            var hi: usize = num_leaves;
            while (lo + 1 < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.leaf_starts[mid] <= data_index) lo = mid else hi = mid;
            }
            return @intCast(lo);
        }

        /// Increments the provided leaf index until it points to the leaf_vols that includes flat_index.
        fn nextVolIndex(self: *const Self, leaf_idx_ptr: *CurveIndex, data_index: usize) VolIndex {
            std.debug.assert(data_index < self.num_volumes); // else the walk runs off the end
            while (data_index >= self.leaf_starts[@as(usize, leaf_idx_ptr.*) + 1]) {
                leaf_idx_ptr.* += 1;
            }
            return .{
                .leaf = leaf_idx_ptr.*,
                .offset = @intCast(data_index - self.leaf_starts[leaf_idx_ptr.*]),
            };
        }
    };
}

const testing = std.testing;
const test_alloc = testing.allocator;
const test_capacity = 1000;
const Indexer2f = index.Indexer2f;

test "square tree init + deinit" {
    // check for memory leaks
    const Tree2x2 = SquareTree(Indexer2f(.Morton4, 1), Ball2f, u16);
    var qt = try Tree2x2.init(test_alloc, .{ 0, 0 }, .{ 1, 1 }, test_capacity, 0);
    defer qt.deinit(test_alloc);
    const Tree4x2 = SquareTree(Indexer2f(.Zigzag16, 1), Ball2f, u16);
    var ht = try Tree4x2.init(test_alloc, .{ 0, 0 }, .{ 1, 1 }, test_capacity, 0);
    defer ht.deinit(test_alloc);
}

test "square tree add remove" {
    const IndexerM2x4 = Indexer2f(.Morton16, 1);
    const QuadTree = SquareTree(IndexerM2x4, Ball2f, u32);
    var qt = try QuadTree.init(test_alloc, .{ 0, 0 }, .{ 1, 1 }, test_capacity, 0);
    defer qt.deinit(test_alloc);
    const test_bodies = [_]Ball2f{
        .{ .centre = .{ 0.2, 0.0 }, .radius = 0.4 },
        .{ .centre = .{ 0.2, 0.5 }, .radius = 0.2 },
        .{ .centre = .{ 0.2, 0.9 }, .radius = 0.1 },
    };
    const indexes = calc.getRange(u32, test_bodies.len);
    try qt.add(&test_bodies, &indexes);
    try testing.expectEqual(3, qt.num_volumes);
    try qt.build();

    // check volumes retrieved by id come back unchanged
    for (0..QuadTree.num_leaves) |leaf_num_usize| {
        const leaf_num: QuadTree.CurveIndex = @intCast(leaf_num_usize);
        for (qt.getLeafVolumes(leaf_num), qt.getLeafIds(leaf_num)) |v, id| {
            try testing.expectEqual(test_bodies[id].centre, v.centre);
            try testing.expectEqual(test_bodies[id].radius, v.radius);
        }
    }
    qt.clear();
    try testing.expectEqual(0, qt.num_volumes);
}

test "hex tree overlap ball" {
    const HexTree2 = SquareTree(Indexer2f(.Zigzag16, 1), Ball2f, u16);
    var tree = try HexTree2.init(test_alloc, .{ 0, 0 }, .{ 1, 1 }, test_capacity, 8);
    defer tree.deinit(test_alloc);
    var balls = [3]Ball2f{
        .{ .centre = .{ 0.2, 0.0 }, .radius = 0.4 },
        .{ .centre = .{ 0.2, 0.5 }, .radius = 0.2 },
        .{ .centre = .{ 0.2, 0.7 }, .radius = 0.1 },
    };
    const indexes = calc.getRange(u16, balls.len);
    try tree.add(balls[0..], &indexes);
    try tree.buildParallel(testing.io);
    var pairs_buf: [16][2]u16 = undefined;
    const query_ids = [_]u16{ 4, 5, 6 };
    const query_regions = [_]Ball2f{
        .{ .centre = .{ 0.9, 0.5 }, .radius = 0.1 },
        .{ .centre = .{ -3.5, -3.5 }, .radius = 1.0 },
        .{ .centre = .{ 0.2, 0.5 }, .radius = 0.2 },
    };
    // query balls 4 and 5 overlap nothing; 6 overlaps all 3 stored balls
    const ext_overlaps = try tree.findExtOverlapsParallel(
        testing.io,
        &pairs_buf,
        &query_ids,
        &query_regions,
    );
    const expected_ext = [_][2]u16{ .{ 0, 6 }, .{ 1, 6 }, .{ 2, 6 } };
    calc.sortPairsLexicographic(u16, ext_overlaps);
    try testing.expectEqualSlices([2]u16, &expected_ext, ext_overlaps);
    // a overlaps b, and b overlaps c, but a does not overlap c.
    const self_overlaps = try tree.findSelfOverlapsParallel(testing.io, &pairs_buf);
    calc.sortPairsLexicographic(u16, self_overlaps);
    const expected_self = [_][2]u16{ .{ 0, 1 }, .{ 1, 2 } };
    try testing.expectEqualSlices([2]u16, &expected_self, self_overlaps);
}

test "short overlap buffer returns a capacity error" {
    const Tree = SquareTree(Indexer2f(.Zigzag16, 1), Ball2f, u32);
    var tree = try Tree.init(test_alloc, .{ -1, -1 }, .{ 1, 1 }, 16, 0);
    defer tree.deinit(test_alloc);
    const balls: [16]Ball2f = @splat(.{ .centre = .{ 0, 0 }, .radius = 0.5 });
    const ids = calc.getRange(u32, balls.len);

    // add the volumes and check the expected error ius retturned
    try tree.add(&balls, &ids);
    try tree.build();
    var buf: [32][2]u32 = undefined;
    const result_st = tree.findSelfOverlaps(buf[0..4]);
    const result_mt = tree.findSelfOverlapsParallel(testing.io, buf[0..4]);
    try testing.expectError(error.BufferCapacityExceeded, result_st);
    try testing.expectError(error.BufferCapacityExceeded, result_mt);
}

test "hex tree overlap box" {
    const HexTree2 = SquareTree(Indexer2f(.Zigzag16, 1), Box2f, u16);
    var tree = try HexTree2.init(test_alloc, .{ 0, 0 }, .{ 1, 1 }, test_capacity, 0);
    defer tree.deinit(test_alloc);
    const boxes = [_]Box2f{
        .{ .min = .{ -0.2, -0.4 }, .max = .{ 0.6, 0.4 } },
        .{ .min = .{ 0.0, 0.3 }, .max = .{ 0.4, 0.7 } },
        .{ .min = .{ 0.1, 0.6 }, .max = .{ 0.3, 0.8 } },
    };

    const indexes = calc.getRange(u16, boxes.len);
    try tree.add(&boxes, &indexes);
    try tree.buildParallel(testing.io);
    const query_ids = [_]u16{ 4, 5, 6 };
    const query_regions = [_]Box2f{
        .{ .min = .{ 0.8, 0.4 }, .max = .{ 1.0, 0.6 } },
        .{ .min = @splat(-4.5), .max = @splat(-2.5) },
        .{ .min = .{ 0.0, 0.3 }, .max = .{ 0.4, 0.7 } },
    };
    // query boxes 4 and 5 overlap nothing; 6 overlaps all 3 stored boxes
    var id_buf: [16][2]u16 = undefined;
    const ext_overlaps = try tree.findExtOverlaps(&id_buf, &query_ids, &query_regions);
    const expected_ext = [_][2]u16{ .{ 0, 6 }, .{ 1, 6 }, .{ 2, 6 } };
    calc.sortPairsLexicographic(u16, ext_overlaps);
    try testing.expectEqualSlices([2]u16, &expected_ext, ext_overlaps);
    // a overlaps b, and b overlaps c, but a does not overlap c.
    const self_overlaps = try tree.findSelfOverlapsParallel(testing.io, &id_buf);
    calc.sortPairsLexicographic(u16, self_overlaps);
    const expected_self = [_][2]u16{ .{ 0, 1 }, .{ 1, 2 } };
    try testing.expectEqualSlices([2]u16, &expected_self, self_overlaps);
}

test "tree occupancy counts are accurate" {
    const seed = test_utils.getClockBasedRngSeed(testing.io);
    var prng = std.Random.DefaultPrng.init(seed);
    errdefer test_utils.printErrorMessageForRandomSeed(seed);
    var pos_dist = prob.ProbDensityFunc{
        .normal = .{ .mean = 0.0, .stddev = 1.0 },
    };
    const Indexer = Indexer2f(.Zigzag16, 1);
    const Tree = SquareTree(Indexer, Ball2f, u16);
    var tree = try Tree.init(test_alloc, .{ -4, -4 }, .{ 4, 4 }, test_capacity, 1);
    defer tree.deinit(test_alloc);
    var centres: [test_capacity]Vec2f = undefined;
    var balls: [test_capacity]Ball2f = undefined;
    pos_dist.fillVec2f(prng.random(), centres[0..]);
    for (0..test_capacity) |i| balls[i] = .{ .centre = centres[i], .radius = 0.1 };
    const indexes = calc.getRange(Tree.ClientId, test_capacity);
    try tree.add(&balls, &indexes);
    try tree.build();

    // compute leaf occupancy rates
    var leaf_counts: [Tree.num_leaves]usize = @splat(0);
    for (centres) |centre| {
        const leaf = tree.indexer.getLeafIndexForPoint(centre);
        leaf_counts[leaf] += 1;
    }
    var max_leaf_count: usize = 0;
    for (leaf_counts) |c| {
        max_leaf_count = @max(max_leaf_count, c);
    }
    const tree_max_leaf_occ = try tree.getMaxLeafOccupancy();
    try testing.expectEqual(max_leaf_count, tree_max_leaf_occ);

    // compute top-occupancy
    var sum_top_occupancy: usize = 0;
    for (0..Tree.nodes_in_level[0]) |i| {
        const leaf_start = Indexer.getFirstLeafSuccessor(0, @truncate(i));
        const leaf_end = leaf_start + Indexer.getNumberLeafSuccessors(0);
        var occupancy_i: usize = 0;
        for (leaf_start..leaf_end) |j| occupancy_i += leaf_counts[j];
        const tree_i_occupancy = try tree.getOccupancyUnderNode(0, @truncate(i));
        try testing.expectEqual(occupancy_i, tree_i_occupancy);
        sum_top_occupancy += occupancy_i;
    }
    try testing.expectEqual(test_capacity, sum_top_occupancy);
}

test "parallel build matches serial build" {
    const seed = test_utils.getClockBasedRngSeed(testing.io);
    var prng = std.Random.DefaultPrng.init(seed);
    errdefer test_utils.printErrorMessageForRandomSeed(seed);
    const random = prng.random();
    const capacity = 40_000;
    const balls = try test_alloc.alloc(Ball2f, capacity);
    defer test_alloc.free(balls);
    const ids = try test_alloc.alloc(u32, capacity);
    defer test_alloc.free(ids);
    for (ids, 0..) |*id, i| id.* = @intCast(i);

    inline for (.{
        Indexer2f(.Morton4, 1), // fewer leaves than sort buckets
        Indexer2f(.Morton64, 1),
        Indexer2f(.Morton128, 3),
        Indexer2f(.Morton256, 1),
        Indexer2f(.Morton256, 8),
        Indexer2f(.Zigzag64, 2),
        Indexer2f(.Spring256, 1),
    }) |Indexer| {
        const Tree = SquareTree(Indexer, Ball2f, u32);
        var serial = try Tree.init(test_alloc, .{ -4, -4 }, .{ 4, 4 }, capacity, 8);
        defer serial.deinit(test_alloc);
        var parallel = try Tree.init(test_alloc, .{ -4, -4 }, .{ 4, 4 }, capacity, 8);
        defer parallel.deinit(test_alloc);
        // includes counts on both sides of the threshold for building in parallel
        for ([_]usize{ 0, 1, 5, 1000, 20_011, capacity }) |n| {
            for (balls[0..n]) |*ball| ball.* = .{
                .centre = .{ 1.5 * random.floatNorm(f32), 1.5 * random.floatNorm(f32) },
                .radius = 0.1 * random.float(f32),
            };
            serial.clear();
            try serial.add(balls[0..n], ids[0..n]);
            try serial.build();
            parallel.clear();
            try parallel.add(balls[0..n], ids[0..n]);
            try parallel.buildParallel(testing.io);
            try testing.expectEqual(serial.max_half_extent, parallel.max_half_extent);
            try testing.expectEqualSlices(Tree.StartIndex, serial.leaf_starts, parallel.leaf_starts);
            try testing.expectEqualSlices(u32, serial.leaf_ids[0..n], parallel.leaf_ids[0..n]);
            try testing.expectEqualSlices(Ball2f, serial.leaf_vols[0..n], parallel.leaf_vols[0..n]);
            for (serial.node_bvs, parallel.node_bvs) |expected, actual| {
                try testing.expectEqualSlices(Box2f, expected, actual);
            }
        }
    }
}

test "overfull leaf returns a capacity error" {
    const Tree = SquareTree(Indexer2f(.Morton64, 1), Ball2f, u32);
    const count = math.maxInt(u16) + 1;
    var tree = try Tree.init(test_alloc, .{ 0, 0 }, .{ 1, 1 }, count, 4);
    defer tree.deinit(test_alloc);
    const balls = try test_alloc.alloc(Ball2f, count);
    defer test_alloc.free(balls);
    @memset(balls, .{ .centre = .{ 0.5, 0.5 }, .radius = 0.1 });
    const ids = try test_alloc.alloc(u32, count);
    defer test_alloc.free(ids);
    @memset(ids, 0);
    try tree.add(balls, ids);
    try testing.expectError(error.LeafCapacityExceeded, tree.build());
    try testing.expectError(error.LeafCapacityExceeded, tree.buildParallel(testing.io));
    try testing.expectError(error.TreeNotBuilt, tree.getMaxLeafOccupancy());
}
