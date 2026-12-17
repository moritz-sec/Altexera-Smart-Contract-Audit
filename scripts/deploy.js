const fs = require("fs");
const path = require("path");
const hre = require("hardhat");

/**
 * BSC mainnet settlement addresses. These are not configurable on chain id 56.
 * The settlement logic runs off-chain; this script only deploys the on-chain contracts.
 */
const BSC_MAINNET_CHAIN_ID = 56;
const MANIFEST_PATH = path.join(__dirname, "..", "deploy_manifest.json");
const SAFE_ABI = [
  "function getOwners() view returns (address[])",
  "function getThreshold() view returns (uint256)",
];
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

/// ALT-09: a contract botManager is not enough. Verify it is a Gnosis Safe with a real
/// owner set and a threshold that requires more than one signer.
async function verifySafeBotManager(botManager) {
  const safe = new hre.ethers.Contract(botManager, SAFE_ABI, hre.ethers.provider);
  let owners;
  let threshold;
  try {
    owners = await safe.getOwners();
    threshold = await safe.getThreshold();
  } catch {
    throw new Error(
      `BOT_MANAGER is not a Gnosis Safe: getOwners()/getThreshold() failed for ${botManager}`
    );
  }

  if (threshold < 2n) {
    throw new Error(`BOT_MANAGER Safe threshold must be at least 2, got ${threshold.toString()}`);
  }
  if (BigInt(owners.length) < threshold) {
    throw new Error(
      `BOT_MANAGER Safe has ${owners.length} owners, below its threshold of ${threshold.toString()}`
    );
  }
  for (const owner of owners) {
    if (!hre.ethers.isAddress(owner) || owner === hre.ethers.ZeroAddress) {
      throw new Error(`BOT_MANAGER Safe contains an invalid owner: ${owner}`);
    }
  }

  return { owners, threshold };
}

/// Writes the deployment facts required by ALT-09. Existing fields are preserved so a
/// later deployment can extend, not silently erase, the manifest.
async function writeDeploymentManifest(entry) {
  let existing = {};
  try {
    existing = JSON.parse(await fs.promises.readFile(MANIFEST_PATH, "utf8"));
  } catch (err) {
    if (err.code !== "ENOENT") throw err;
  }

  const manifest = {
    ...existing,
    chainId: entry.chainId,
    vault: entry.vault,
    botManager: entry.botManager,
    botManagerOwners: entry.botManagerOwners,
    botManagerThreshold: entry.botManagerThreshold,
    timestamp: new Date().toISOString(),
    deployer: entry.deployer,
  };
  await fs.promises.writeFile(MANIFEST_PATH, `${JSON.stringify(manifest, null, 2)}\n`);
  return MANIFEST_PATH;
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
  let safeInfo = null;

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
      throw new Error("BOT_MANAGER must not be the deployer address. Use a Gnosis Safe with at least 2 signers (3-of-5 recommended).");
    }
    await requireContract("BOT_MANAGER (multisig)", botManager);
    safeInfo = await verifySafeBotManager(botManager);

    bots = (process.env.BOTS || "")
      .split(",")
      .map((s) => s.trim())
      .filter(Boolean);
    if (bots.length === 0) {
      throw new Error("BOTS must be set to at least one bot address on BSC mainnet; the deployer is not used as a fallback.");
    }

    console.log("USDT:                 ", usdt);
    console.log("WBNB:                 ", wbnb);
    console.log("Chainlink BNB/USD:    ", priceFeed);
    console.log("RelayRouterV3:        ", relay);
    console.log("Yield source (Aave V3 Pool): ", yieldSource);
    console.log("BOT_MANAGER Safe owners:      ", safeInfo.owners.join(", "));
    console.log("BOT_MANAGER Safe threshold:   ", safeInfo.threshold.toString());
  } else {
    const mocks = await deployMocks(deployer);
    usdt = mocks.usdt;
    wbnb = mocks.wbnb;
    yieldSource = mocks.yieldSource;
    priceFeed = mocks.priceFeed;
    relay = mocks.relay;

    // The constructor rejects a manager equal to the deployer. Use ENV or a throwaway address locally.
    botManager = process.env.BOT_MANAGER || hre.ethers.Wallet.createRandom().address;
    if (process.env.BOT_MANAGER) {
      const code = await hre.ethers.provider.getCode(botManager);
      if (code !== "0x") safeInfo = await verifySafeBotManager(botManager);
      else console.warn("BOT_MANAGER is an EOA outside BSC mainnet; Safe verification skipped.");
    }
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

  const vaultAddress = await vault.getAddress();
  const manifestPath = await writeDeploymentManifest({
    chainId: providerChainId,
    vault: vaultAddress,
    botManager,
    botManagerOwners: safeInfo ? safeInfo.owners : [],
    botManagerThreshold: safeInfo ? safeInfo.threshold.toString() : null,
    deployer: deployer.address,
  });

  const coverage = await vault.MIN_COVERAGE_DAYS();
  console.log("AltexeraSecureVault:  ", vaultAddress);
  console.log("botManager:           ", botManager);
  console.log("MIN_COVERAGE_DAYS:    ", coverage.toString());
  console.log("Initial bots:         ", bots.join(", "));
  console.log("Deployment manifest:  ", manifestPath);
  console.log("\nZero-trust: no owner, no upgradeability, no admin withdrawal.");
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
