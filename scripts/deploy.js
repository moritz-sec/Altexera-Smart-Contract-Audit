const hre = require("hardhat");

/**
 * BSC mainnet settlement addresses. These are not configurable on chain id 56.
 * The settlement logic runs off-chain; this script only deploys the on-chain contracts.
 */
const BSC_MAINNET_CHAIN_ID = 56;
const BSC_MAINNET = Object.freeze({
  USDT: "0x55d398326f99059fF775485246999027B3197955",
  WBNB: "0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c",
  CHAINLINK_BNB_USD: "0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE",
  RELAY_ROUTER_V3: "0xb92fe925dc43a0ecde6c8b1a2709c170ec4fff4f",
  // Aave V3 Pool proxy on BNB Chain (chain id 56). Never a mock, never the Venus Comptroller.
  YIELD_SOURCE: "0x6807dc923806fE8Fd134338EABCA509979a7e0cB",
});

async function deployMocks(deployer) {
  const MockERC20 = await hre.ethers.getContractFactory("MockERC20");
  const usdt = await MockERC20.deploy();
  await usdt.waitForDeployment();

  const MockWBNB = await hre.ethers.getContractFactory("MockWBNB");
  const wbnb = await MockWBNB.deploy();
  await wbnb.waitForDeployment();

  const MockYieldSource = await hre.ethers.getContractFactory("MockYieldSource");
  const yieldSource = await MockYieldSource.deploy();
  await yieldSource.waitForDeployment();

  const MockPriceFeed = await hre.ethers.getContractFactory("MockPriceFeed");
  const priceFeed = await MockPriceFeed.deploy();
  await priceFeed.waitForDeployment();

  const MockRelayRouter = await hre.ethers.getContractFactory("MockRelayRouter");
  const relay = await MockRelayRouter.deploy();
  await relay.waitForDeployment();

  console.log("MockERC20 (USDT):     ", await usdt.getAddress());
  console.log("MockWBNB:             ", await wbnb.getAddress());
  console.log("MockYieldSource:      ", await yieldSource.getAddress());
  console.log("MockPriceFeed:        ", await priceFeed.getAddress());
  console.log("MockRelayRouter:      ", await relay.getAddress());

  return {
    usdt: await usdt.getAddress(),
    wbnb: await wbnb.getAddress(),
    yieldSource: await yieldSource.getAddress(),
    priceFeed: await priceFeed.getAddress(),
    relay: await relay.getAddress(),
  };
}

async function requireContract(label, address) {
  if (!hre.ethers.isAddress(address) || address === hre.ethers.ZeroAddress) {
    throw new Error(`${label} is not a valid address: ${address}`);
  }
  const code = await hre.ethers.provider.getCode(address);
  if (code === "0x") throw new Error(`${label} has no code on this chain: ${address}`);
  return address;
}

async function main() {
  const [deployer] = await hre.ethers.getSigners();
  const network = hre.network.name;
  const net = await hre.ethers.provider.getNetwork();
  const providerChainId = Number(net.chainId);
  const configChainId = Number(hre.network.config.chainId);
  const isBscMainnet = network === "bsc" || providerChainId === BSC_MAINNET_CHAIN_ID;

  console.log("Deployer:", deployer.address);
  console.log("Network: ", network, `(config ${configChainId}, provider ${providerChainId})`);

  // The network config and the node must agree. A mismatch means the wrong chain or a bad RPC.
  if (configChainId !== providerChainId) {
    throw new Error(`chainId mismatch: config ${configChainId} != provider ${providerChainId}`);
  }

  let usdt;
  let wbnb;
  let yieldSource;
  let priceFeed;
  let relay;
  let botManager;
  let bots;

  if (isBscMainnet) {
    if (providerChainId !== BSC_MAINNET_CHAIN_ID) {
      throw new Error(`BSC mainnet expected chainId ${BSC_MAINNET_CHAIN_ID}, got ${providerChainId}`);
    }
    // External addresses are locked. ENV overrides are ignored on mainnet by design (D-01).
    usdt = BSC_MAINNET.USDT;
    wbnb = BSC_MAINNET.WBNB;
    priceFeed = BSC_MAINNET.CHAINLINK_BNB_USD;
    relay = BSC_MAINNET.RELAY_ROUTER_V3;
    yieldSource = BSC_MAINNET.YIELD_SOURCE;

    for (const envName of ["USDT", "WBNB", "CHAINLINK_BNB_USD", "RELAY_ROUTER_V3", "YIELD_SOURCE"]) {
      if (process.env[envName]) {
        console.warn(`Ignoring ${envName}: external addresses are locked on chain id 56.`);
      }
    }

    await requireContract("USDT", usdt);
    await requireContract("WBNB", wbnb);
    await requireContract("Chainlink BNB/USD", priceFeed);
    await requireContract("RelayRouterV3", relay);
    await requireContract("Aave V3 Pool (YIELD_SOURCE)", yieldSource);

    // R-03: production manager must be a multisig, never the deployer key.
    botManager = process.env.BOT_MANAGER;
    if (!botManager || !hre.ethers.isAddress(botManager) || botManager === hre.ethers.ZeroAddress) {
      throw new Error("BOT_MANAGER must be set to a multisig address on BSC mainnet.");
    }
    if (botManager.toLowerCase() === deployer.address.toLowerCase()) {
      throw new Error("BOT_MANAGER must not be the deployer address. Use a Gnosis Safe (3-of-5).");
    }
    await requireContract("BOT_MANAGER (multisig)", botManager);

    bots = process.env.BOTS
      ? process.env.BOTS.split(",").map((s) => s.trim()).filter(Boolean)
      : [deployer.address];

    console.log("USDT:                 ", usdt);
    console.log("WBNB:                 ", wbnb);
    console.log("Chainlink BNB/USD:    ", priceFeed);
    console.log("RelayRouterV3:        ", relay);
    console.log("Yield source (Aave V3 Pool): ", yieldSource);
  } else {
    const mocks = await deployMocks(deployer);
    usdt = mocks.usdt;
    wbnb = mocks.wbnb;
    yieldSource = mocks.yieldSource;
    priceFeed = mocks.priceFeed;
    relay = mocks.relay;

    // The constructor rejects a manager equal to the deployer. Use ENV or a throwaway address locally.
    botManager = process.env.BOT_MANAGER || hre.ethers.Wallet.createRandom().address;
    bots = process.env.BOTS
      ? process.env.BOTS.split(",").map((s) => s.trim()).filter(Boolean)
      : [deployer.address];
  }

  const calendar = await (await hre.ethers.getContractFactory("SlotCalendar")).deploy();
  await calendar.waitForDeployment();
  const slotBook = await (
    await hre.ethers.getContractFactory("SlotBook", {
      libraries: { SlotCalendar: await calendar.getAddress() },
    })
  ).deploy();
  await slotBook.waitForDeployment();
  const engine = await (
    await hre.ethers.getContractFactory("YieldEngine", {
      libraries: { SlotCalendar: await calendar.getAddress(), SlotBook: await slotBook.getAddress() },
    })
  ).deploy();
  await engine.waitForDeployment();

  const Vault = await hre.ethers.getContractFactory("AltexeraSecureVault", {
    libraries: { YieldEngine: await engine.getAddress() },
  });
  const vault = await Vault.deploy(
    botManager,
    bots,
    usdt,
    wbnb,
    yieldSource,
    priceFeed,
    relay
  );
  await vault.waitForDeployment();

  const coverage = await vault.MIN_COVERAGE_DAYS();
  console.log("AltexeraSecureVault:  ", await vault.getAddress());
  console.log("botManager:           ", botManager);
  console.log("MIN_COVERAGE_DAYS:    ", coverage.toString());
  console.log("Initial bots:         ", bots.join(", "));
  console.log("\nZero-trust: no owner, no upgradeability, no admin withdrawal.");
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
