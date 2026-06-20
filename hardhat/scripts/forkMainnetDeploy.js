const { ethers, network } = require("hardhat");

async function main() {
  const rpcUrl = process.env.MAINNET_PROVIDER_URL;
  const unlockAccounts = process.env.UNLOCK_ACCOUNTS
    ? process.env.UNLOCK_ACCOUNTS.split(",")
    : ["0xf977814e90da44bfa03b6295a0616a897441acec"];
  const blockNumber = process.env.FORK_BLOCK_NUMBER || "50000000";
  const adminAddress = process.env.ADMIN_ADDRESS || "";

  if (!rpcUrl) {
    throw new Error(
      "MAINNET_PROVIDER_URL is required. Set it to a public RPC endpoint before running this script."
    );
  }

  console.log(`Forking BSC mainnet at block ${blockNumber}`);
  await network.provider.request({
    method: "hardhat_reset",
    params: [
      {
        forking: {
          jsonRpcUrl: rpcUrl,
          blockNumber: Number(blockNumber),
        },
      },
    ],
  });

  const unlocked = [];
  for (const account of unlockAccounts) {
    await network.provider.request({
      method: "hardhat_impersonateAccount",
      params: [account],
    });

    await network.provider.request({
      method: "hardhat_setBalance",
      params: [account, ethers.toBeHex(ethers.parseEther("1000"))],
    });

    const signer = await ethers.getSigner(account);
    unlocked.push(signer);
    console.log(`Unlocked ${account} with 1000 ETH-equivalent gas`);
  }

  const deployer = unlocked[0];
  const ContractFactory = await ethers.getContractFactory(
    "UltimateMultiFlashloanContract",
    deployer
  );

  console.log(`Deploying UltimateMultiFlashloanContract from ${deployer.address}`);
  const contract = await ContractFactory.deploy();
  await contract.waitForDeployment();
  const contractAddress = await contract.getAddress();

  console.log(`Contract deployed at: ${contractAddress}`);
  console.log(`Owner: ${await contract.owner()}`);
  console.log(
    `Deployer: ${deployer.address}`
  );

  if (adminAddress) {
    await contract.connect(deployer).setAdmin(0, adminAddress);
    console.log(`Admin slot 0 set to: ${adminAddress}`);
  }

  console.log(
    `Deployment summary: contract=${contractAddress} owner=${await contract.owner()}`
  );
}

main().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
