require("@nomicfoundation/hardhat-toolbox");

const MAINNET_PROVIDER_URL = process.env.MAINNET_PROVIDER_URL || "";
const TESTNET_PROVIDER_URL = process.env.TESTNET_PROVIDER_URL || "";
const PRIVATE_KEY = process.env.PRIVATE_KEY || "";
const hasValidPrivateKey = PRIVATE_KEY.startsWith("0x") && PRIVATE_KEY.length === 66;

const hardhatNetworkConfig = {
  allowUnlimitedContractSize: true,
  chainId: 31337,
};

if (MAINNET_PROVIDER_URL) {
  hardhatNetworkConfig.forking = {
    url: MAINNET_PROVIDER_URL,
    blockNumber: 50000000,
  };
}

/** @type import('hardhat/config').HardhatUserConfig */
module.exports = {
  networks: {
    hardhat: hardhatNetworkConfig,
    testnet: {
      url: TESTNET_PROVIDER_URL,
      accounts: hasValidPrivateKey ? [PRIVATE_KEY] : [],
    },
    mainnet: {
      url: MAINNET_PROVIDER_URL,
      accounts: hasValidPrivateKey ? [PRIVATE_KEY] : [],
    },
  },
  solidity: {
    version: "0.8.20",
  },
};
