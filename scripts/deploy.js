const hre = require("hardhat");

/**
 * BSC mainnet settlement addresses.
 * The AI "brain" is off-chain; this script only deploys the on-chain "hands".
 */
const BSC_MAINNET = {
  USDT: "0x55d398326f99059fF775485246999027B3197955",
  WBNB: "0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c",
  CHAINLINK_BNB_USD: "0x0567F2323251f0Aab15c8dFb1967E4e8A7D42aeE",
  RELAY_ROUTER_V3: "0xb92fe925dc43a0ecde6c8b1a2709c170ec4fff4f",
  // Aave V3 Pool proxy on BNB Chain (chain id 56). Never a mock, never the Venus Comptroller.
  YIELD_SOURCE: "0x6807dc923806fE8Fd134338EABCA509979a7e0cB",
};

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

async function main() {
  const [deployer] = await hre.ethers.getSigners();
  const network = hre.network.name;
  const chainId = Number(hre.network.config.chainId);
  const isBscMainnet = network === "bsc" || chainId === 56;
  console.log("Deployer:", deployer.address);
  console.log("Network: ", network, `(chainId ${chainId})`);

  const botManager = process.env.BOT_MANAGER || deployer.address;
  const bots = process.env.BOTS
    ? process.env.BOTS.split(",").map((s) => s.trim()).filter(Boolean)
    : [deployer.address];

  let usdt;
  let wbnb;
  let yieldSource;
  let priceFeed;
  let relay;

  if (isBscMainnet) {
    usdt = process.env.USDT || BSC_MAINNET.USDT;
    wbnb = process.env.WBNB || BSC_MAINNET.WBNB;
    priceFeed = process.env.CHAINLINK_BNB_USD || BSC_MAINNET.CHAINLINK_BNB_USD;
    relay = process.env.RELAY_ROUTER_V3 || BSC_MAINNET.RELAY_ROUTER_V3;

    // Mainnet must use the Aave V3 Pool. Never deploy a mock here.
    yieldSource = process.env.YIELD_SOURCE || BSC_MAINNET.YIELD_SOURCE;
    if (
      !yieldSource ||
      !hre.ethers.isAddress(yieldSource) ||
      yieldSource === hre.ethers.ZeroAddress
    ) {
      throw new Error(
        "BSC mainnet requires YIELD_SOURCE to be the Aave V3 Pool " +
          "(default: 0x6807dc923806fE8Fd134338EABCA509979a7e0cB). " +
          "MockYieldSource is not allowed on mainnet."
      );
    }
    if (process.env.USE_MOCK_YIELD_SOURCE === "true") {
      throw new Error("MockYieldSource is not allowed on BSC mainnet.");
    }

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

  console.log("AltexeraSecureVault:  ", await vault.getAddress());
  console.log("botManager:           ", botManager);
  console.log("Initial bots:         ", bots.join(", "));
  console.log("\nZero-trust: no owner, no upgradeability, no admin withdrawal.");
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
