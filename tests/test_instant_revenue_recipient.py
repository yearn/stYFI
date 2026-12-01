from ape import reverts, Contract
from pytest import fixture

DAY_LENGTH = 24 * 60 * 60
EPOCH_LENGTH = 14 * DAY_LENGTH
PERIOD_LENGTH = 6 * EPOCH_LENGTH
UNIT = 10**18
SMALL_UNIT = 10**6

@fixture
def token(project, deployer):
    return project.MockToken.deploy(sender=deployer)

@fixture
def vault(project, deployer, token):
    return project.MockVault.deploy(token, sender=deployer)

@fixture
def implementation(project, deployer):
    return project.Team.deploy(sender=deployer)

@fixture
def registry(chain, project, deployer, genesis, implementation):
    chain.pending_timestamp = genesis
    registry = project.TeamRegistry.deploy(genesis, sender=deployer)
    registry.set_implementation(implementation, sender=deployer)
    return registry

@fixture
def team(networks, accounts, deployer, alice, registry):
    team = registry.add_team("A", alice, sender=deployer).return_value[1]
    networks.active_provider.set_balance(team, UNIT)
    return accounts[team]

@fixture
def accountant(project, deployer):
    return project.TeamAccountant.deploy(sender=deployer)

@fixture
def distributor(project, deployer, genesis, vault):
    return project.RewardDistributor.deploy(genesis, vault, sender=deployer)

@fixture
def recipient(project, deployer, alice, bob, genesis, vault, registry, accountant, distributor):
    recipient = project.InstantRevenueRecipient.deploy(genesis, vault, [8000, 1000, 1000], sender=deployer)
    recipient.set_registry(registry, sender=deployer)
    recipient.set_accountant(accountant, sender=deployer)
    recipient.set_reward_distributor(distributor, sender=deployer)
    recipient.set_treasury(bob, sender=deployer)
    recipient.set_reward_epoch_offset(3, sender=deployer)
    recipient.set_operator(alice, sender=deployer)
    accountant.set_operator(recipient, True, sender=deployer)
    return recipient

@fixture
def oracle(project, deployer):
    return project.MockOracle.deploy(sender=deployer)

def test_deposit(chain, deployer, bob, genesis, token, vault, accountant, distributor, recipient, oracle, team):
    period = 0
    oracle.set_price(vault, 2 * UNIT, sender=deployer)
    recipient.set_price_oracle(vault, oracle, sender=deployer)

    token.mint(team, 75 * UNIT, sender=deployer)
    token.approve(vault, 75 * UNIT, sender=team)
    vault.deposit(75 * UNIT, sender=team)
    vault.approve(recipient, 75 * UNIT, sender=team)

    chain.pending_timestamp = genesis + 7 * EPOCH_LENGTH
    period = 1

    # do a deposit
    assert vault.balanceOf(team) == 75 * UNIT
    assert vault.balanceOf(recipient) == 0
    assert vault.balanceOf(bob) == 0
    assert vault.balanceOf(distributor) == 0
    for i in range(8):
        assert distributor.epoch_rewards(8 + i) == 0
    assert accountant.global_revenues(period) == 0
    assert accountant.team_revenues(team, period) == 0
    assert recipient.deposit(vault, 75 * UNIT, sender=team).return_value == (1, 150 * UNIT)
    assert vault.balanceOf(team) == 0
    assert vault.balanceOf(recipient) == 15 * UNIT // 2
    assert vault.balanceOf(bob) == 15 * UNIT // 2
    assert vault.balanceOf(distributor) == 60 * UNIT
    assert distributor.epoch_rewards(8) == 0
    for i in range(6):
        assert distributor.epoch_rewards(9 + i) == 10 * UNIT
    assert distributor.epoch_rewards(15) == 0
    assert accountant.global_revenues(period) == 150 * UNIT
    assert accountant.team_revenues(team, period) == 150 * UNIT

def test_to_styfi(chain, deployer, alice, genesis, token, vault, distributor, recipient):
    token.mint(deployer, 30 * UNIT, sender=deployer)
    token.approve(vault, 30 * UNIT, sender=deployer)
    vault.deposit(30 * UNIT, recipient, sender=deployer)

    assert recipient.last_balance() == 0
    assert recipient.sum_balance() == 0
    assert recipient.used(0) == 0
    assert vault.balanceOf(distributor) == 0
    assert distributor.epoch_rewards(9) == 0

    chain.pending_timestamp = genesis + 7 * EPOCH_LENGTH

    # we can send 80% of rewards manually to stYFI in one or multiple steps
    with chain.isolate():
        recipient.to_styfi_rewards(24 * UNIT, sender=alice)
        assert recipient.last_balance() == 6 * UNIT
        assert recipient.sum_balance() == 30 * UNIT
        assert recipient.used(0) == 24 * UNIT
        assert vault.balanceOf(distributor) == 24 * UNIT
        assert distributor.epoch_rewards(9) == 4 * UNIT

    with chain.isolate():
        recipient.to_styfi_rewards(12 * UNIT, sender=alice)
        assert recipient.last_balance() == 18 * UNIT
        assert recipient.sum_balance() == 30 * UNIT
        assert recipient.used(0) == 12 * UNIT
        assert vault.balanceOf(distributor) == 12 * UNIT
        assert distributor.epoch_rewards(9) == 2 * UNIT
        recipient.to_styfi_rewards(12 * UNIT, sender=alice)
        assert recipient.last_balance() == 6 * UNIT
        assert recipient.sum_balance() == 30 * UNIT
        assert recipient.used(0) == 24 * UNIT
        assert vault.balanceOf(distributor) == 24 * UNIT
        assert distributor.epoch_rewards(9) == 4 * UNIT

    # but we cant send >80%
    with reverts():
        recipient.to_styfi_rewards(24 * UNIT + 6, sender=alice)

def test_to_yeth(chain, project, deployer, alice, bob, token, vault, recipient):
    factory = Contract("0xbC587a495420aBB71Bbd40A0e291B64e80117526")
    auction = factory.createNewAuction("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2", bob, sender=deployer).return_value
    auction = project.MockAuction.at(auction)
    auction.enable(vault, sender=deployer)

    recipient.set_operator(alice, sender=deployer)
    recipient.set_recovery_auction(auction, sender=deployer)

    token.mint(deployer, 20 * UNIT, sender=deployer)
    token.approve(vault, 20 * UNIT, sender=deployer)
    vault.deposit(20 * UNIT, recipient, sender=deployer)

    assert recipient.last_balance() == 0
    assert recipient.sum_balance() == 0
    assert recipient.used(1) == 0
    assert vault.balanceOf(bob) == 0

    # we can send 10% of all tokens to recovery
    with chain.isolate():
        recipient.to_yeth_recovery(2 * UNIT, sender=alice)
        assert recipient.last_balance() == 18 * UNIT
        assert recipient.sum_balance() == 20 * UNIT
        assert recipient.used(2) == 2 * UNIT
        assert vault.balanceOf(auction) == 2 * UNIT

    # but we cant send 10% + 1
    with reverts():
        recipient.to_yeth_recovery(2 * UNIT + 1, sender=alice)

def test_to_yeth_permissionless(chain, project, deployer, alice, bob, charlie, token, vault, recipient):
    factory = Contract("0x55B3830B4D85e6868c73f00A2e857e9AdbF89568")
    auction = factory.createNewAuction("0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2", bob, sender=deployer).return_value
    auction = project.MockAuction.at(auction)

    recipient.set_operator(alice, sender=deployer)
    recipient.set_recovery_auction(auction, sender=deployer)

    auction.transferGovernance(recipient, sender=deployer)
    recipient.recovery_auction_call(auction.acceptGovernance.encode_input(), sender=deployer)
    recipient.recovery_auction_call(auction.setGovernanceOnlyKick.encode_input(True), sender=deployer)
    recipient.recovery_auction_call(auction.enable.encode_input(vault), sender=deployer)

    token.mint(deployer, 30 * UNIT, sender=deployer)
    token.approve(vault, 30 * UNIT, sender=deployer)
    vault.deposit(30 * UNIT, recipient, sender=deployer)

    # without a max size permissionless auctions are not allowed
    with reverts():
        recipient.to_yeth_recovery(sender=charlie)

    recipient.set_recovery_parameters(UNIT // 2, 2 * UNIT, DAY_LENGTH, sender=deployer)

    # permissionless kick
    assert vault.balanceOf(recipient) == 30 * UNIT
    recipient.to_yeth_recovery(sender=charlie)
    assert vault.balanceOf(recipient) == 28 * UNIT

    chain.pending_timestamp += 2 * DAY_LENGTH

    # second auction, remaining amount is sent
    with chain.isolate():
        recipient.to_yeth_recovery(sender=charlie)
        assert vault.balanceOf(recipient) == 27 * UNIT

    # cant supply a custom amount
    with reverts():
        recipient.to_yeth_recovery(UNIT, sender=charlie)

    # cant auction if minimum size is not met
    recipient.set_recovery_parameters(UNIT + 1, 2 * UNIT, DAY_LENGTH, sender=deployer)
    with reverts():
        recipient.to_yeth_recovery(sender=charlie)
