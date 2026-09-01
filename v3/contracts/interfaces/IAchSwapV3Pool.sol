// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity >=0.5.0;

import './pool/IAchSwapV3PoolImmutables.sol';
import './pool/IAchSwapV3PoolState.sol';
import './pool/IAchSwapV3PoolDerivedState.sol';
import './pool/IAchSwapV3PoolActions.sol';
import './pool/IAchSwapV3PoolOwnerActions.sol';
import './pool/IAchSwapV3PoolEvents.sol';

/// @title The interface for a AchSwap V3 Pool
/// @notice A AchSwap pool facilitates swapping and automated market making between any two assets that strictly conform
/// to the ERC20 specification
/// @dev The pool interface is broken up into many smaller pieces
interface IAchSwapV3Pool is
    IAchSwapV3PoolImmutables,
    IAchSwapV3PoolState,
    IAchSwapV3PoolDerivedState,
    IAchSwapV3PoolActions,
    IAchSwapV3PoolOwnerActions,
    IAchSwapV3PoolEvents
{

}
