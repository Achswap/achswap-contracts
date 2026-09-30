// SPDX-License-Identifier: GPL-3.0
pragma solidity 0.8.24;

import {IPoolManager, IUnlockCallback, PoolKey, BalanceDelta, BalanceDeltaLib} from "../interfaces/IShared.sol";

interface IExtsload {
    function extsload(bytes32[] calldata slots) external view returns (bytes32[] memory);
}

interface IERC20Lite {
    function transfer(address to, uint256 amount) external returns (bool);
}

/// @notice State reader for the off-chain router. Not deployed: the router injects this runtime
///         code at a scratch address with eth_call state overrides, so nothing here holds funds,
///         permissions or state. The write-shaped functions (quotes, probes) only ever run inside
///         a reverted or simulated call.
///
/// Packed pool record (both readCL and readV4), big-endian:
///   status u8 | sqrtPriceX96 u160 | tick i24 | liquidity u128 | fee u24 | protocolFee u24 |
///   tickSpacing i24 | wordLo i16 | wordHi i16 | tickCount u32 | ticks[tickCount]
/// tick entry: tick i24 | liquidityGross u128 | liquidityNet i128  (35 bytes)
/// status: 1 = complete, 2 = tick range truncated to [wordLo, wordHi], 0 = unreadable.
contract AchPoolLens is IUnlockCallback {
    int24 private constant MIN_TICK = -887272;
    int24 private constant MAX_TICK = 887272;
    uint160 private constant MIN_SQRT_RATIO = 4295128739;
    uint160 private constant MAX_SQRT_RATIO = 1461446703485210103287273052203988822378723970342;
    uint256 private constant HEADER = 1 + 20 + 3 + 16 + 3 + 3 + 3 + 2 + 2 + 4;
    uint256 private constant TICK_BYTES = 35;
    uint256 private constant V4_POOLS_SLOT = 6;

    error QuoteResult(int256 amount0, int256 amount1);
    error CallbackResult(bytes4 selector, int256 amount0, int256 amount1);

    struct Header {
        uint8 status;
        uint160 sqrtPriceX96;
        int24 tick;
        uint128 liquidity;
        uint24 fee;
        uint24 protocolFee;
        int24 tickSpacing;
        int16 wordLo;
        int16 wordHi;
    }

    // ── V2 ───────────────────────────────────────────────────────────────────────────────

    /// @notice reserve0, reserve1 per pair; reserve0 = type(uint256).max when unreadable.
    function readV2(address[] calldata pairs) external view returns (uint256[] memory out) {
        out = new uint256[](pairs.length * 2);
        for (uint256 i; i < pairs.length; ++i) {
            (bool ok, bytes memory r) = pairs[i].staticcall(abi.encodeWithSelector(0x0902f1ac));
            if (ok && r.length >= 64) {
                (out[2 * i], out[2 * i + 1]) = abi.decode(r, (uint256, uint256));
            } else {
                out[2 * i] = type(uint256).max;
            }
        }
    }

    // ── Uniswap-V3-style pools (V3 forks, Slipstream) ─────────────────────────────────────

    function readCL(address[] calldata pools, uint256 maxWords) external view returns (bytes[] memory out) {
        out = new bytes[](pools.length);
        for (uint256 i; i < pools.length; ++i) out[i] = _readCL(pools[i], maxWords, false);
    }

    /// @notice readCL for pools whose tick bitmap is indexed by the raw tick (word = tick >> 8)
    ///         instead of tick / tickSpacing, e.g. Lunya's concentrated pools.
    function readCLRaw(address[] calldata pools, uint256 maxWords) external view returns (bytes[] memory out) {
        out = new bytes[](pools.length);
        for (uint256 i; i < pools.length; ++i) out[i] = _readCL(pools[i], maxWords, true);
    }

    function _readCL(address pool, uint256 maxWords, bool rawBitmap) private view returns (bytes memory) {
        Header memory h;
        (bool ok, bytes memory r) = pool.staticcall(abi.encodeWithSelector(0x3850c7bd)); // slot0()
        if (!ok || r.length < 64) return _pack(h, new int24[](0), new uint256[](0));
        (uint256 price, int256 tick) = abi.decode(r, (uint256, int256));
        (ok, r) = pool.staticcall(abi.encodeWithSelector(0x1a686502)); // liquidity()
        if (!ok || r.length < 32) return _pack(h, new int24[](0), new uint256[](0));
        uint256 liquidity = abi.decode(r, (uint256));
        (ok, r) = pool.staticcall(abi.encodeWithSelector(0xd0c93a7c)); // tickSpacing()
        if (!ok || r.length < 32) return _pack(h, new int24[](0), new uint256[](0));
        int256 spacing = abi.decode(r, (int256));
        (ok, r) = pool.staticcall(abi.encodeWithSelector(0xddca3f43)); // fee()
        uint256 fee = ok && r.length >= 32 ? abi.decode(r, (uint256)) : 0;
        if (spacing <= 0 || spacing > 32767 || price == 0 || price >> 160 != 0 || liquidity >> 128 != 0
            || tick < MIN_TICK || tick > MAX_TICK || fee >> 24 != 0) {
            return _pack(h, new int24[](0), new uint256[](0));
        }
        h.sqrtPriceX96 = uint160(price);
        h.tick = int24(tick);
        h.liquidity = uint128(liquidity);
        h.fee = uint24(fee);
        h.tickSpacing = int24(spacing);
        int24 unit = rawBitmap ? int24(1) : h.tickSpacing; // ticks per bitmap position
        (h.wordLo, h.wordHi, h.status) = _wordRange(h.tick, unit, maxWords);

        uint256 words = uint256(int256(h.wordHi) - int256(h.wordLo) + 1);
        uint256[] memory bitmaps = new uint256[](words);
        uint256 count;
        for (uint256 w; w < words; ++w) {
            int16 word = int16(int256(h.wordLo) + int256(w));
            (ok, r) = pool.staticcall(abi.encodeWithSelector(0x5339c296, word)); // tickBitmap(int16)
            if (!ok || r.length < 32) { h.status = 0; return _pack(h, new int24[](0), new uint256[](0)); }
            bitmaps[w] = abi.decode(r, (uint256));
            count += _popcount(bitmaps[w]);
        }
        int24[] memory ticks = new int24[](count);
        uint256[] memory infos = new uint256[](count * 2);
        uint256 n;
        for (uint256 w; w < words; ++w) {
            uint256 bits = bitmaps[w];
            while (bits != 0) {
                uint256 bit = _lsb(bits);
                bits &= bits - 1;
                int24 t = int24((int256(h.wordLo) + int256(w)) * 256 + int256(bit)) * unit;
                (ok, r) = pool.staticcall(abi.encodeWithSelector(0xf30dba93, t)); // ticks(int24)
                if (!ok || r.length < 64) { h.status = 0; return _pack(h, new int24[](0), new uint256[](0)); }
                (uint256 gross, int256 net) = abi.decode(r, (uint256, int256));
                ticks[n] = t;
                infos[2 * n] = gross;
                infos[2 * n + 1] = uint256(net);
                ++n;
            }
        }
        return _pack(h, ticks, infos);
    }

    // ── Lunya (Arc): what the next swap is charged ───────────────────────────────────────

    /// @notice Per Lunya pool: the fee the next swap pays in pips (slot0's, or the plugin's
    ///         currentFee() when the plugin has DYNAMIC_FEE), the fee token (0 the input, 1 token0,
    ///         2 token1; 255 when the pool is unreadable), and whether the plugin's beforeSwap would
    ///         revert (a SecurityModule status other than Active halts trading).
    function readLunya(address[] calldata pools)
        external view returns (uint256[] memory fee, uint256[] memory feeToken, bool[] memory halted)
    {
        fee = new uint256[](pools.length);
        feeToken = new uint256[](pools.length);
        halted = new bool[](pools.length);
        for (uint256 i; i < pools.length; ++i) {
            address pool = pools[i];
            (bool ok, bytes memory r) = pool.staticcall(abi.encodeWithSelector(0x3850c7bd)); // slot0()
            (bool okToken, bytes memory rToken) = pool.staticcall(abi.encodeWithSelector(0x647846a5)); // feeToken()
            if (!ok || r.length < 96 || !okToken || rToken.length < 32) { feeToken[i] = 255; continue; }
            (,, uint256 slotFee) = abi.decode(r, (uint256, int256, uint256));
            fee[i] = slotFee;
            feeToken[i] = abi.decode(rToken, (uint256));
            (ok, r) = pool.staticcall(abi.encodeWithSelector(0xef01df4f)); // plugin()
            address plugin = ok && r.length >= 32 ? abi.decode(r, (address)) : address(0);
            (ok, r) = pool.staticcall(abi.encodeWithSelector(0x581a7599)); // pluginConfig()
            uint256 config = ok && r.length >= 32 ? abi.decode(r, (uint256)) : 0;
            if (plugin == address(0) || config & ((1 << 2) | (1 << 10)) == 0) continue; // BEFORE_SWAP | DYNAMIC_FEE
            if (config & (1 << 10) != 0) {
                (ok, r) = plugin.staticcall(abi.encodeWithSignature("currentFee()"));
                if (!ok || r.length < 32) { feeToken[i] = 255; continue; }
                fee[i] = abi.decode(r, (uint256));
            }
            (ok, r) = plugin.staticcall(abi.encodeWithSignature("status()"));
            halted[i] = ok && r.length >= 32 && abi.decode(r, (uint256)) != 0;
        }
    }

    // ── Uniswap V4 through extsload ──────────────────────────────────────────────────────

    function readV4(address manager, bytes32[] calldata ids, int24[] calldata spacings, uint256 maxWords)
        external view returns (bytes[] memory out)
    {
        require(ids.length == spacings.length, "length");
        out = new bytes[](ids.length);
        for (uint256 i; i < ids.length; ++i) out[i] = _readV4(manager, ids[i], spacings[i], maxWords);
    }

    function _readV4(address manager, bytes32 id, int24 spacing, uint256 maxWords) private view returns (bytes memory) {
        Header memory h;
        if (spacing <= 0) return _pack(h, new int24[](0), new uint256[](0));
        uint256 state = uint256(keccak256(abi.encode(id, V4_POOLS_SLOT)));
        bytes32[] memory slots = new bytes32[](2);
        slots[0] = bytes32(state);
        slots[1] = bytes32(state + 3);
        bytes32[] memory values = IExtsload(manager).extsload(slots);
        uint256 slot0 = uint256(values[0]);
        h.sqrtPriceX96 = uint160(slot0);
        if (h.sqrtPriceX96 == 0) return _pack(h, new int24[](0), new uint256[](0));
        h.tick = int24(int256(slot0 >> 160));
        h.protocolFee = uint24(slot0 >> 184);
        h.fee = uint24(slot0 >> 208);
        h.liquidity = uint128(uint256(values[1]));
        h.tickSpacing = spacing;
        (h.wordLo, h.wordHi, h.status) = _wordRange(h.tick, spacing, maxWords);

        uint256 words = uint256(int256(h.wordHi) - int256(h.wordLo) + 1);
        slots = new bytes32[](words);
        bytes32 bitmapBase = bytes32(state + 5);
        for (uint256 w; w < words; ++w) {
            slots[w] = keccak256(abi.encode(int16(int256(h.wordLo) + int256(w)), bitmapBase));
        }
        values = IExtsload(manager).extsload(slots);
        uint256 count;
        for (uint256 w; w < words; ++w) count += _popcount(uint256(values[w]));
        int24[] memory ticks = new int24[](count);
        bytes32[] memory tickSlots = new bytes32[](count);
        bytes32 ticksBase = bytes32(state + 4);
        uint256 n;
        for (uint256 w; w < words; ++w) {
            uint256 bits = uint256(values[w]);
            while (bits != 0) {
                uint256 bit = _lsb(bits);
                bits &= bits - 1;
                int24 t = int24((int256(h.wordLo) + int256(w)) * 256 + int256(bit)) * spacing;
                ticks[n] = t;
                tickSlots[n] = keccak256(abi.encode(t, ticksBase));
                ++n;
            }
        }
        uint256[] memory infos = new uint256[](count * 2);
        if (count != 0) {
            bytes32[] memory tickValues = IExtsload(manager).extsload(tickSlots);
            for (uint256 k; k < count; ++k) {
                uint256 packed = uint256(tickValues[k]);
                infos[2 * k] = uint128(packed);
                infos[2 * k + 1] = uint256(int256(int128(int256(packed >> 128))));
            }
        }
        return _pack(h, ticks, infos);
    }

    // ── Exact quotes by simulation (reverting) ───────────────────────────────────────────

    /// @notice Exact V4 swap deltas for each input amount, hooks included. A failed amount
    ///         returns (0, 0). Deltas are the caller's: input negative, output positive.
    function quoteV4(address manager, PoolKey calldata key, bool zeroForOne, uint256[] calldata amounts, bytes calldata hookData)
        external returns (int256[] memory out)
    {
        out = new int256[](amounts.length * 2);
        for (uint256 i; i < amounts.length; ++i) {
            try this.quoteV4Once(manager, key, zeroForOne, amounts[i], hookData) {}
            catch (bytes memory reason) {
                if (reason.length == 68 && bytes4(reason) == QuoteResult.selector) {
                    (out[2 * i], out[2 * i + 1]) = _decodePair(reason);
                }
            }
        }
    }

    function quoteV4Once(address manager, PoolKey calldata key, bool zeroForOne, uint256 amount, bytes calldata hookData) external {
        require(msg.sender == address(this), "self");
        IPoolManager(manager).unlock(abi.encode(key, zeroForOne, amount, hookData));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        (PoolKey memory key, bool zeroForOne, uint256 amount, bytes memory hookData) =
            abi.decode(data, (PoolKey, bool, uint256, bytes));
        BalanceDelta delta = IPoolManager(msg.sender).swap(key, IPoolManager.SwapParams(
            zeroForOne, -int256(amount), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1
        ), hookData);
        revert QuoteResult(BalanceDeltaLib.amount0(delta), BalanceDeltaLib.amount1(delta));
    }

    /// @notice Exact pool deltas for each input amount on any Uniswap-V3-style pool, whatever
    ///         its callback is called. Also reports the callback selector the pool used.
    function quoteCL(address pool, bool zeroForOne, uint256[] calldata amounts)
        external returns (bytes4 selector, int256[] memory out)
    {
        out = new int256[](amounts.length * 2);
        for (uint256 i; i < amounts.length; ++i) {
            try this.quoteCLOnce(pool, zeroForOne, amounts[i]) {}
            catch (bytes memory reason) {
                if (reason.length == 100 && bytes4(reason) == CallbackResult.selector) {
                    bytes4 s;
                    int256 a0;
                    int256 a1;
                    assembly ("memory-safe") {
                        s := mload(add(reason, 36))
                        a0 := mload(add(reason, 68))
                        a1 := mload(add(reason, 100))
                    }
                    selector = s;
                    out[2 * i] = a0;
                    out[2 * i + 1] = a1;
                }
            }
        }
    }

    function quoteCLOnce(address pool, bool zeroForOne, uint256 amount) external {
        require(msg.sender == address(this), "self");
        (bool ok, bytes memory reason) = pool.call(abi.encodeWithSelector(0x128acb08, address(this), zeroForOne,
            int256(amount), zeroForOne ? MIN_SQRT_RATIO + 1 : MAX_SQRT_RATIO - 1, bytes("")));
        ok;
        assembly ("memory-safe") { revert(add(reason, 32), mload(reason)) }
    }

    /// @dev Any pool callback of the (int256, int256, bytes) shape ends the quote here.
    fallback() external {
        require(msg.data.length >= 68, "callback data");
        (int256 amount0, int256 amount1) = abi.decode(msg.data[4:], (int256, int256));
        revert CallbackResult(msg.sig, amount0, amount1);
    }

    // ── V2 fee discovery (needs a funded simulation) ─────────────────────────────────────

    /// @notice Sends amountIn of tokenIn (which this lens must hold in the simulation) to the
    ///         pair, then tries each (multiplier / denominator) from the lowest fee up. Returns
    ///         the index of the first fee the pair accepts, or type(uint256).max.
    function probeV2Fee(address pair, address tokenIn, uint256 amountIn, uint32[] calldata multipliers, uint32 denominator)
        external returns (uint256)
    {
        (uint256 reserveIn, uint256 reserveOut, bool zeroForOne) = _v2Reserves(pair, tokenIn);
        require(IERC20Lite(tokenIn).transfer(pair, amountIn), "transfer");
        for (uint256 i; i < multipliers.length; ++i) {
            uint256 inWithFee = amountIn * multipliers[i];
            uint256 out = inWithFee * reserveOut / (reserveIn * denominator + inWithFee);
            if (out == 0) continue;
            try this.v2SwapOnce(pair, zeroForOne ? 0 : out, zeroForOne ? out : 0) { return i; } catch {}
        }
        return type(uint256).max;
    }

    function v2SwapOnce(address pair, uint256 out0, uint256 out1) external {
        require(msg.sender == address(this), "self");
        (bool ok,) = pair.call(abi.encodeWithSelector(0x022c0d9f, out0, out1, address(this), bytes("")));
        require(ok, "swap");
    }

    // ── Transfer screening (token taxes) ─────────────────────────────────────────────────

    /// @notice How `token` moves between a real holder and a fresh address. Runs with this code
    ///         injected at the holder (a pool, or the V4 PoolManager: the address a swap's
    ///         tokens really leave from and arrive at) and at `peer`. Sends `amount` (0 = a
    ///         thousandth of the holder's balance) to peer, which sends everything it received
    ///         back. A plain ERC-20 reports (0, amount, amount, amount); a transfer tax, reflection
    ///         or a balance-changing hook shows up as received or returned below sent.
    /// @return status 0 ok, 1 the holder has nothing to send, 2 the send failed, 3 the send-back failed
    function probeTransfer(address token, address peer, uint256 amount)
        external returns (uint8 status, uint256 sent, uint256 received, uint256 returned)
    {
        if (amount == 0) amount = _balance(token, address(this)) / 1000;
        if (amount == 0) return (1, 0, 0, 0);
        sent = amount;
        uint256 before = _balance(token, peer);
        if (!_send(token, peer, amount)) return (2, sent, 0, 0);
        uint256 afterPeer = _balance(token, peer);
        received = afterPeer > before ? afterPeer - before : 0;
        before = _balance(token, address(this));
        try AchPoolLens(peer).sendAll(token, address(this), received) returns (bool ok) {
            if (!ok) return (3, sent, received, 0);
        } catch {
            return (3, sent, received, 0);
        }
        uint256 afterHolder = _balance(token, address(this));
        returned = afterHolder > before ? afterHolder - before : 0;
    }

    /// @dev The peer half of probeTransfer.
    function sendAll(address token, address to, uint256 amount) external returns (bool) {
        return _send(token, to, amount);
    }

    function _send(address token, address to, uint256 amount) private returns (bool) {
        (bool ok, bytes memory r) = token.call(abi.encodeWithSelector(IERC20Lite.transfer.selector, to, amount));
        return ok && (r.length == 0 || (r.length >= 32 && abi.decode(r, (bool))));
    }

    function _balance(address token, address account) private view returns (uint256) {
        (bool ok, bytes memory r) = token.staticcall(abi.encodeWithSelector(0x70a08231, account));
        return ok && r.length >= 32 ? abi.decode(r, (uint256)) : 0;
    }

    function _v2Reserves(address pair, address tokenIn) private view returns (uint256 reserveIn, uint256 reserveOut, bool zeroForOne) {
        (bool ok, bytes memory r) = pair.staticcall(abi.encodeWithSelector(0x0dfe1681)); // token0()
        require(ok && r.length >= 32, "token0");
        zeroForOne = abi.decode(r, (address)) == tokenIn;
        (ok, r) = pair.staticcall(abi.encodeWithSelector(0x0902f1ac));
        require(ok && r.length >= 64, "reserves");
        (uint256 r0, uint256 r1) = abi.decode(r, (uint256, uint256));
        (reserveIn, reserveOut) = zeroForOne ? (r0, r1) : (r1, r0);
    }

    // ── helpers ─────────────────────────────────────────────────────────────────────────

    function _wordRange(int24 tick, int24 spacing, uint256 maxWords) private pure returns (int16 lo, int16 hi, uint8 status) {
        int256 minWord = _floorDiv(_floorDiv(MIN_TICK, spacing), 256);
        int256 maxWord = _floorDiv(_floorDiv(MAX_TICK, spacing), 256);
        status = 1;
        if (maxWords != 0 && uint256(maxWord - minWord + 1) > maxWords) {
            int256 current = _floorDiv(_floorDiv(tick, spacing), 256);
            int256 half = int256(maxWords / 2);
            int256 start = current - half;
            if (start < minWord) start = minWord;
            int256 end = start + int256(maxWords) - 1;
            if (end > maxWord) { end = maxWord; start = end - int256(maxWords) + 1; }
            minWord = start;
            maxWord = end;
            status = 2;
        }
        lo = int16(minWord);
        hi = int16(maxWord);
    }

    function _floorDiv(int256 a, int256 b) private pure returns (int256 q) {
        q = a / b;
        if (a % b != 0 && (a < 0) != (b < 0)) --q;
    }

    function _popcount(uint256 x) private pure returns (uint256 c) {
        while (x != 0) { x &= x - 1; ++c; }
    }

    function _lsb(uint256 x) private pure returns (uint256 r) {
        r = 255;
        if (x & type(uint128).max > 0) r -= 128; else x >>= 128;
        if (x & type(uint64).max > 0) r -= 64; else x >>= 64;
        if (x & type(uint32).max > 0) r -= 32; else x >>= 32;
        if (x & type(uint16).max > 0) r -= 16; else x >>= 16;
        if (x & type(uint8).max > 0) r -= 8; else x >>= 8;
        if (x & 0xf > 0) r -= 4; else x >>= 4;
        if (x & 0x3 > 0) r -= 2; else x >>= 2;
        if (x & 0x1 > 0) r -= 1;
    }

    function _decodePair(bytes memory reason) private pure returns (int256 a, int256 b) {
        assembly ("memory-safe") {
            a := mload(add(reason, 36))
            b := mload(add(reason, 68))
        }
    }

    function _pack(Header memory h, int24[] memory ticks, uint256[] memory infos) private pure returns (bytes memory out) {
        uint256 count = ticks.length;
        out = new bytes(HEADER + count * TICK_BYTES);
        uint256 word = uint256(h.status) << 248;
        word |= uint256(h.sqrtPriceX96) << 88;
        word |= uint256(uint24(h.tick)) << 64;
        word |= uint256(h.liquidity >> 64);
        uint256 word2 = uint256(uint64(h.liquidity)) << 192;
        word2 |= uint256(h.fee) << 168;
        word2 |= uint256(h.protocolFee) << 144;
        word2 |= uint256(uint24(h.tickSpacing)) << 120;
        word2 |= uint256(uint16(h.wordLo)) << 104;
        word2 |= uint256(uint16(h.wordHi)) << 88;
        word2 |= uint256(uint32(count)) << 56;
        // Sequential 32-byte stores into a fresh buffer: each store's zero tail is either
        // overwritten by the next field or lies past the end of `out`, which is the last
        // allocation, so nothing live is clobbered.
        assembly ("memory-safe") {
            let p := add(out, 32)
            mstore(p, word)
            mstore(add(p, 32), word2)
        }
        uint256 offset = HEADER;
        for (uint256 i; i < count; ++i) {
            uint256 gross = infos[2 * i];
            uint256 net = infos[2 * i + 1];
            // tick i24 | gross u128 | net i128 = 35 bytes.
            uint256 a = (uint256(uint24(ticks[i])) << 232) | ((gross & type(uint128).max) << 104) | ((net & type(uint128).max) >> 24);
            uint256 b = (net & 0xffffff) << 232;
            assembly ("memory-safe") {
                let p := add(add(out, 32), offset)
                mstore(p, a)
                mstore(add(p, 32), b)
            }
            offset += TICK_BYTES;
        }
    }
}
