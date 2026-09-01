import { BigNumber } from 'ethers'
import { ethers } from 'hardhat'
import { MockTimeAchSwapV3Pool } from '../../typechain/MockTimeAchSwapV3Pool'
import { TestERC20 } from '../../typechain/TestERC20'
import { AchSwapV3Factory } from '../../typechain/AchSwapV3Factory'
import { TestAchSwapV3Callee } from '../../typechain/TestAchSwapV3Callee'
import { TestAchSwapV3Router } from '../../typechain/TestAchSwapV3Router'
import { MockTimeAchSwapV3PoolDeployer } from '../../typechain/MockTimeAchSwapV3PoolDeployer'

import { Fixture } from 'ethereum-waffle'

interface FactoryFixture {
  factory: AchSwapV3Factory
}

async function factoryFixture(): Promise<FactoryFixture> {
  const factoryFactory = await ethers.getContractFactory('AchSwapV3Factory')
  const factory = (await factoryFactory.deploy()) as AchSwapV3Factory
  return { factory }
}

interface TokensFixture {
  token0: TestERC20
  token1: TestERC20
  token2: TestERC20
}

async function tokensFixture(): Promise<TokensFixture> {
  const tokenFactory = await ethers.getContractFactory('TestERC20')
  const tokenA = (await tokenFactory.deploy(BigNumber.from(2).pow(255))) as TestERC20
  const tokenB = (await tokenFactory.deploy(BigNumber.from(2).pow(255))) as TestERC20
  const tokenC = (await tokenFactory.deploy(BigNumber.from(2).pow(255))) as TestERC20

  const [token0, token1, token2] = [tokenA, tokenB, tokenC].sort((tokenA, tokenB) =>
    tokenA.address.toLowerCase() < tokenB.address.toLowerCase() ? -1 : 1
  )

  return { token0, token1, token2 }
}

type TokensAndFactoryFixture = FactoryFixture & TokensFixture

interface PoolFixture extends TokensAndFactoryFixture {
  swapTargetCallee: TestAchSwapV3Callee
  swapTargetRouter: TestAchSwapV3Router
  createPool(
    fee: number,
    tickSpacing: number,
    firstToken?: TestERC20,
    secondToken?: TestERC20
  ): Promise<MockTimeAchSwapV3Pool>
}

// Monday, October 5, 2020 9:00:00 AM GMT-05:00
export const TEST_POOL_START_TIME = 1601906400

export const poolFixture: Fixture<PoolFixture> = async function (): Promise<PoolFixture> {
  const { factory } = await factoryFixture()
  const { token0, token1, token2 } = await tokensFixture()

  const MockTimeAchSwapV3PoolDeployerFactory = await ethers.getContractFactory('MockTimeAchSwapV3PoolDeployer')
  const MockTimeAchSwapV3PoolFactory = await ethers.getContractFactory('MockTimeAchSwapV3Pool')

  const calleeContractFactory = await ethers.getContractFactory('TestAchSwapV3Callee')
  const routerContractFactory = await ethers.getContractFactory('TestAchSwapV3Router')

  const swapTargetCallee = (await calleeContractFactory.deploy()) as TestAchSwapV3Callee
  const swapTargetRouter = (await routerContractFactory.deploy()) as TestAchSwapV3Router

  return {
    token0,
    token1,
    token2,
    factory,
    swapTargetCallee,
    swapTargetRouter,
    createPool: async (fee, tickSpacing, firstToken = token0, secondToken = token1) => {
      const mockTimePoolDeployer = (await MockTimeAchSwapV3PoolDeployerFactory.deploy()) as MockTimeAchSwapV3PoolDeployer
      const tx = await mockTimePoolDeployer.deploy(
        factory.address,
        firstToken.address,
        secondToken.address,
        fee,
        tickSpacing
      )

      const receipt = await tx.wait()
      const poolAddress = receipt.events?.[0].args?.pool as string
      return MockTimeAchSwapV3PoolFactory.attach(poolAddress) as MockTimeAchSwapV3Pool
    },
  }
}
