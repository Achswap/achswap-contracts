import { abi as POOL_ABI } from '@AchSwap/v3-core/artifacts/contracts/AchSwapV3Pool.sol/AchSwapV3Pool.json'
import { Contract, Wallet } from 'ethers'
import { IAchSwapV3Pool } from '../../typechain'

export default function poolAtAddress(address: string, wallet: Wallet): IAchSwapV3Pool {
  return new Contract(address, POOL_ABI, wallet) as IAchSwapV3Pool
}
