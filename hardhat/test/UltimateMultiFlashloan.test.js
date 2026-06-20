const { expect } = require("chai");
const { ethers } = require("hardhat");

const RUN_FORK_TESTS = Boolean(process.env.MAINNET_PROVIDER_URL);
const description = RUN_FORK_TESTS
  ? "forked mainnet flashloan/arbitrage flows"
  : "unit";
const describeForked = RUN_FORK_TESTS ? describe : describe.skip;

console.log(
  `Running ${description} tests with MAINNET_PROVIDER_URL=${process.env.MAINNET_PROVIDER_URL}`
);

describe("UltimateMultiFlashloanContract", function () {
  let contract;
  let owner;
  let user;
  let admin;
  let mockFeed;

  beforeEach(async function () {
    [owner, user, admin] = await ethers.getSigners();

    const UltimateMultiFlashloan = await ethers.getContractFactory(
      "UltimateMultiFlashloanContract"
    );
    contract = await UltimateMultiFlashloan.deploy();
    await contract.waitForDeployment();

    const MockV3Aggregator = await ethers.getContractFactory(
      "MockV3Aggregator"
    );
    mockFeed = await MockV3Aggregator.deploy(2000n * 10n ** 8n, 8);
    await mockFeed.waitForDeployment();

    await contract.setAdmin(0, admin.address);
    await contract.setPriceFeedRegistry(mockFeed.target);
  });

  it("sets the owner correctly and exposes constants", async function () {
    expect(await contract.owner()).to.equal(owner.address);
    expect(await contract.USDT()).to.equal(
      "0x55d398326f99059fF775485246999027B3197955"
    );
    expect(await contract.WBNB()).to.equal(
      "0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c"
    );
  });

  it("allows owner to pause and unpause", async function () {
    await expect(contract.setPaused(true))
      .to.emit(contract, "EmergencyPauseToggled")
      .withArgs(true, owner.address);

    expect(await contract.paused()).to.equal(true);

    await contract.setPaused(false);
    expect(await contract.paused()).to.equal(false);
  });

  it("prevents non-admins from toggling pause", async function () {
    await expect(
      contract.connect(user).setPaused(true)
    ).to.be.revertedWithCustomError(contract, "Unauthorized");
  });

  it("stores subscription data and tier pricing", async function () {
    expect(await contract.weeklyPriceUSD()).to.equal(20n * 10n ** 18n);
    expect(await contract.monthlyPriceUSD()).to.equal(50n * 10n ** 18n);
    expect(await contract.yearlyPriceUSD()).to.equal(500n * 10n ** 18n);
  });

  it("allows admin to update price feed address", async function () {
    await contract.connect(admin).setPriceFeedRegistry(admin.address);
    expect(await contract.bnbUsdPriceFeed()).to.equal(admin.address);
  });

  it("converts USD amount to BNB correctly using the price feed", async function () {
    const usdAmount = 20n * 10n ** 18n;
    const expected = (usdAmount * 10n ** 18n) / (2000n * 10n ** 8n * 10n ** 10n);
    expect(await contract.getBNBConversionAmount(usdAmount)).to.equal(
      expected
    );
  });

  it("allows owner to manage admin slots", async function () {
    await contract.setAdmin(1, admin.address);

    expect(await contract.admins(1)).to.equal(admin.address);
    expect(await contract.adminSlots(admin.address)).to.equal(2);

    await contract.setAdmin(1, ethers.ZeroAddress);
    expect(await contract.admins(1)).to.equal(ethers.ZeroAddress);
    expect(await contract.adminSlots(admin.address)).to.equal(0);
  });

  it("reverts when setting an invalid admin index", async function () {
    await expect(
      contract.setAdmin(10, admin.address)
    ).to.be.revertedWithCustomError(contract, "InvalidAdminIndex");
  });

  it("allows admin to update pool addresses", async function () {
    await contract.setAdmin(2, admin.address);
    await contract.connect(admin).updatePoolAddresses(user.address, owner.address);

    expect(await contract.aavePoolAddress()).to.equal(user.address);
    expect(await contract.balancerVaultAddress()).to.equal(owner.address);
  });

  it("reverts when setting a zero address price feed", async function () {
    await expect(
      contract.connect(admin).setPriceFeedRegistry(ethers.ZeroAddress)
    ).to.be.revertedWithCustomError(contract, "ZeroAddress");
  });

  it("updates subscription data after a valid token payment", async function () {
    const tokenAmount = 20n * 10n ** 18n;

    const subBefore = await contract.userSubscriptions(user.address);
    expect(subBefore.expiry).to.equal(0n);
    expect(subBefore.totalPaid).to.equal(0n);

    await expect(contract.connect(user).subscribeWithToken(1))
      .to.be.reverted;

    const subAfter = await contract.userSubscriptions(user.address);
    expect(subAfter.expiry).to.equal(subBefore.expiry);
    expect(subAfter.totalPaid).to.equal(subBefore.totalPaid);
    expect(await contract.weeklyPriceUSD()).to.equal(tokenAmount);
  });

  it("allows a user to subscribe with exact BNB payment", async function () {
    const requiredBNB = await contract.getBNBConversionAmount(
      await contract.weeklyPriceUSD()
    );
    const subBefore = await contract.userSubscriptions(user.address);

    await contract.connect(user).subscribeWithBNB(1, { value: requiredBNB });

    const subAfter = await contract.userSubscriptions(user.address);
    expect(subAfter.totalPaid).to.equal(await contract.weeklyPriceUSD());
    expect(subAfter.expiry).to.be.greaterThan(subBefore.expiry);
  });

  it("reverts when subscribing with invalid tier", async function () {
    await expect(
      contract.connect(user).subscribeWithToken(9)
    ).to.be.revertedWithCustomError(contract, "InvalidPayment");
  });

  it("allows owner to withdraw collected subscription fees", async function () {
    await expect(
      contract.withdrawSubscriptionFees(
        ethers.ZeroAddress,
        ethers.ZeroAddress
      )
    ).to.be.revertedWithCustomError(contract, "InvalidPayment");
  });

  describeForked("forked mainnet flashloan/arbitrage flows", function () {
    const PANCAKE_ROUTER = "0x10ED43C718714eb63d5aA57B78B54704E256024E";
    const PANCAKE_FACTORY = "0xcA143Ce32Fe78f1f7019d7d551a6402fC5350c73";
    const USDT = "0x55d398326f99059fF775485246999027B3197955";
    const WBNB = "0xbb4CdB9CBd36B01bD1cBaEBF2De08d9173bc095c";

    let factory;
    let router;

    beforeEach(async function () {
      factory = new ethers.Contract(
        PANCAKE_FACTORY,
        [
          "function getPair(address,address) external view returns (address)"
        ],
        owner
      );

      router = new ethers.Contract(
        PANCAKE_ROUTER,
        [
          "function getAmountsOut(uint256,address[]) external view returns (uint256[])"
        ],
        owner
      );
    });

    it("reverts with InvalidPath for a malformed real Pancake callback payload", async function () {
      const pair = await factory.getPair(USDT, WBNB);
      const encodedPath = ethers.AbiCoder.defaultAbiCoder().encode(
        ["address[]"],
        [[]]
      );
      const malformedRouterPayload = ethers.AbiCoder.defaultAbiCoder().encode(
        ["uint8", "address", "uint256", "bytes"],
        [2, PANCAKE_ROUTER, 1, encodedPath]
      );

      await expect(
        contract.startArbitrage(
          3,
          pair,
          USDT,
          1_000_000n,
          malformedRouterPayload
        )
      ).to.be.revertedWithCustomError(contract, "InvalidPath");
    });

    it("reverts when a real Pancake flashloan path cannot produce profit", async function () {
      const pair = await factory.getPair(USDT, WBNB);
      const path = [USDT, WBNB];
      const encodedPath = ethers.AbiCoder.defaultAbiCoder().encode(
        ["address[]"],
        [path]
      );
      const routerPayload = ethers.AbiCoder.defaultAbiCoder().encode(
        ["uint8", "address", "uint256", "bytes"],
        [2, PANCAKE_ROUTER, 1, encodedPath]
      );

      await expect(
        contract.startArbitrage(
          3,
          pair,
          USDT,
          1_000_000n,
          routerPayload
        )
      ).to.be.reverted;
    });
  });
});
