# pragma version 0.4.2
# pragma optimize gas
# pragma evm-version cancun
"""
@title Revenue Recipient
@author Yearn Finance
@license GNU AGPLv3
@notice Contract designed to take in team revenues. During submission the reward splits for
        treasury and stYFI automatically get distributed. The rewards for yETH recovery can be
        auctioned off at a later stage. Kicking the auction can be configured as permissionless,
        which can kick auctions at a fixed size.
"""

from ethereum.ercs import IERC20

interface IRevenueRecipient:
    def deposit(_token: address, _amount: uint256) -> (uint256, uint256): nonpayable
implements: IRevenueRecipient

interface IAccountant:
    def adjust_revenue(_team: address, _period: uint256, _amount: uint256, _increment: bool): nonpayable

interface IOracle:
    def price(_asset: address) -> uint256: nonpayable

interface IConverter:
    def convert(_token: address, _amount: uint256): nonpayable

interface IRegistry:
    def is_team(_team: address) -> bool: view

interface IRewardDistributor:
    def token() -> address: view
    def deposit(_epoch: uint256, _amount: uint256): nonpayable

interface IAuction:
    def auctions(_token: address) -> (uint64, uint64, uint128): view
    def kick(_token: address): nonpayable

genesis: public(immutable(uint256))
token: public(immutable(IERC20))
token_split: public(immutable(uint256[3])) # stYFI, treasury, yETH
management: public(address)
pending_management: public(address)
killed: public(bool)
operator: public(address)
registry: public(IRegistry)
accountant: public(IAccountant)
treasury: public(address)
reward_distributor: public(IRewardDistributor)
recovery_auction: public(IAuction)
oracles: public(HashMap[address, address])
converters: public(HashMap[address, address])

last_balance: public(uint256)
sum_balance: public(uint256)
used: public(uint256[3])

reward_epoch_offset: public(uint256)
recovery_min_size: public(uint256)
recovery_max_size: public(uint256)
recovery_cooldown: public(uint256)
recovery_last: public(uint256)

event DepositRevenue:
    team: indexed(address)
    period: indexed(uint256)
    token: address
    amount: uint256
    revenue: uint256

event ConvertToken:
    token: indexed(address)
    converter: address
    amount: uint256

event ToTreasury:
    amount: uint256

event ToRewards:
    epoch: indexed(uint256)
    amount: uint256

event ToRecovery:
    amount: uint256

event Kill: pass

event SetOperator:
    operator: indexed(address)

event SetRegistry:
    registry: indexed(address)

event SetAccountant:
    accountant: indexed(address)

event SetTreasury:
    treasury: indexed(address)

event SetRewardDistributor:
    distributor: indexed(address)

event SetRecoveryAuction:
    auction: indexed(address)

event SetPriceOracle:
    token: indexed(address)
    oracle: address

event SetTokenConverter:
    token: indexed(address)
    converter: address

event SetRewardEpochOffset:
    offset: uint256

event SetRecoveryParameters:
    min: uint256
    max: uint256
    cooldown: uint256

event PendingManagement:
    management: indexed(address)

event SetManagement:
    management: indexed(address)

PRECISION: constant(uint256) = 10**18
BPS_PRECISION: constant(uint256) = 10000
PERIOD_LENGTH: constant(uint256) = 6 * 14 * 24 * 60 * 60
AUCTION_LENGTH: constant(uint256) = 24 * 60 * 60
INCREMENT: constant(bool) = True

@deploy
def __init__(_genesis: uint256, _token: address, _split: uint256[3]):
    """
    @notice Constructor
    @param _genesis Budget period genesis timestamp
    @param _token Main revenue token
    @param _split Token split between stYFI, treasury and yETH (in that order, bps)
    """
    assert _split[0] + _split[1] + _split[2] == BPS_PRECISION

    genesis = _genesis
    token = IERC20(_token)
    token_split = _split

    self.management = msg.sender
    self.operator = msg.sender
    self.treasury = msg.sender
    self.recovery_cooldown = AUCTION_LENGTH

@external
@view
def period() -> uint256:
    """
    @notice Query the current budget period number
    @return The current budget period number
    """
    return self._period()

@external
def deposit(_token: address, _amount: uint256) -> (uint256, uint256):
    """
    @notice Deposit revenue
    @param _token Token address
    @param _amount Token amount
    @return Tuple with: current budget period number, USD value of revenue (18 decimals)
    @dev Can only be called by a registered team
    @dev Only accepts tokens that are whitelisted by having a price oracle assigned
    """
    assert staticcall self.registry.is_team(msg.sender)
    assert not self.killed

    oracle: address = self.oracles[_token]
    assert oracle != empty(address)
    price: uint256 = extcall IOracle(oracle).price(_token)
    assert price > 0

    assert extcall IERC20(_token).transferFrom(msg.sender, self, _amount, default_return_value=True)
    converter: address = self.converters[_token]
    if converter != empty(address):
        assert extcall IERC20(_token).approve(converter, _amount, default_return_value=True)
        extcall IConverter(converter).convert(_token, _amount)

    if _token == token.address:
        # distribute to treasury and stYFI immediately
        self._to_styfi_rewards(_amount * token_split[0] // BPS_PRECISION)
        self._to_treasury(_amount * token_split[1] // BPS_PRECISION)

    period: uint256 = self._period()
    value: uint256 = _amount * price // PRECISION
    extcall self.accountant.adjust_revenue(msg.sender, period, value, INCREMENT)

    log DepositRevenue(team=msg.sender, period=period, token=_token, amount=_amount, revenue=value)
    return period, value

@external
def convert(_token: address, _amount: uint256):
    """
    @notice Convert a token
    @param _token Token address
    @param _amount Token amount
    @dev Can only be called by the operator
    @dev Only accepts tokens that are whitelisted by having a converter assigned
    """
    assert msg.sender == self.operator
    assert not self.killed
    converter: address = self.converters[_token]
    assert converter != empty(address)
    assert extcall IERC20(_token).approve(converter, _amount, default_return_value=True)
    extcall IConverter(converter).convert(_token, _amount)
    log ConvertToken(token=_token, converter=converter, amount=_amount)

@external
def to_styfi_rewards(_amount: uint256):
    """
    @notice Queue the rewards token for distribution to stYFI in the next period
    @param _amount Token amount
    """
    self._to_styfi_rewards(_amount)

@internal
def _to_styfi_rewards(_amount: uint256):
    per_epoch: uint256 = _amount // 6
    if per_epoch == 0:
        return

    amount: uint256 = 6 * per_epoch
    self._use_balance(0, amount)
    distributor: IRewardDistributor = self.reward_distributor
    assert staticcall distributor.token() == token.address
    assert extcall token.approve(distributor.address, amount, default_return_value=True)

    offset: uint256 = self.reward_epoch_offset + self._period() * 6
    for i: uint256 in range(6):
        epoch: uint256 = offset + i
        extcall distributor.deposit(epoch, per_epoch)
        log ToRewards(epoch=epoch, amount=per_epoch)

@external
def to_treasury(_amount: uint256):
    """
    @notice Send tokens to treasury
    @param _amount Token amount
    """
    self._to_treasury(_amount)

@internal
def _to_treasury(_amount: uint256):
    if _amount == 0:
        return

    self._use_balance(1, _amount)
    assert extcall token.transfer(self.treasury, _amount, default_return_value=True)
    log ToTreasury(amount=_amount)

@external
def to_yeth_recovery(_amount: uint256 = max_value(uint256)):
    """
    @notice Auction tokens for yETH recovery
    @param _amount Token amount. Must be max value for permissionless calls
    @dev In permissionless mode the auction size will be however much is available,
         up to the configured maximum auction size. Can only be called if the 
         minimum auction size is reached.
    """
    amount: uint256 = _amount
    if _amount == max_value(uint256):
        amount = self.recovery_max_size
        available: uint256 = self._budget(2) - self.used[2]
        if amount > available:
            amount = available

    if msg.sender != self.operator:
        # permissionless kicks
        assert _amount == max_value(uint256)
        assert amount > 0 and amount >= self.recovery_min_size
        assert block.timestamp >= self.recovery_last + self.recovery_cooldown
    
    self.recovery_last = block.timestamp
    self._use_balance(2, amount)

    # check token is enabled inside the auction
    auction: IAuction = self.recovery_auction
    kicked: uint64 = 0
    scaler: uint64 = 0
    available: uint128 = 0
    kicked, scaler, available = staticcall auction.auctions(token.address)
    assert scaler > 0
    assert block.timestamp >= convert(kicked, uint256) + AUCTION_LENGTH

    assert extcall token.transfer(auction.address, amount, default_return_value=True)
    extcall auction.kick(token.address)
    log ToRecovery(amount=amount)

@external
def sweep(_token: address, _amount: uint256 = max_value(uint256)):
    """
    @notice Transfer out a token
    @param _token The token address
    @param _amount The amount of tokens. Defaults to all
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    amount: uint256 = _amount
    if _amount == max_value(uint256):
        amount = staticcall IERC20(_token).balanceOf(self)

    if _token == token.address:
        assert self.killed

    assert extcall IERC20(_token).transfer(msg.sender, amount, default_return_value=True)

@external
def recovery_auction_call(_data: Bytes[2048]):
    """
    @notice Call a function on the recovery auction contract
    @param _data Calldata
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    raw_call(self.recovery_auction.address, _data)

@external
def kill():
    """
    @notice Kill the revenue recipient, making it unable to accept or redistribute revenue
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.killed = True
    log Kill()

@external
def set_operator(_operator: address):
    """
    @notice Set a new operator
    @param _operator New operator address
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.operator = _operator
    log SetOperator(operator=_operator)

@external
def set_registry(_registry: address):
    """
    @notice Set a new registry
    @param _registry New registry address
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.registry = IRegistry(_registry)
    log SetRegistry(registry=_registry)

@external
def set_accountant(_accountant: address):
    """
    @notice Set a new accountant
    @param _accountant New accountant address
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.accountant = IAccountant(_accountant)
    log SetAccountant(accountant=_accountant)

@external
def set_treasury(_treasury: address):
    """
    @notice Set a new treasury
    @param _treasury New treasury address
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.treasury = _treasury
    log SetTreasury(treasury=_treasury)

@external
def set_reward_distributor(_distributor: address):
    """
    @notice Set a new stYFI reward distributor
    @param _distributor New stYFI reward distributor address
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.reward_distributor = IRewardDistributor(_distributor)
    log SetRewardDistributor(distributor=_distributor)

@external
def set_recovery_auction(_auction: address):
    """
    @notice Set a yETH recovery auction
    @param _auction New yETH recovery auction address
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.recovery_auction = IAuction(_auction)
    log SetRecoveryAuction(auction=_auction)

@external
def set_price_oracle(_token: address, _oracle: address):
    """
    @notice Set a token price oracle
    @param _token Token address
    @param _oracle Oracle address
    @dev The oracle should return the value of 1 wad of tokens in USD (18 decimals)
    @dev Can only be called by management
    """
    assert msg.sender == self.management
    assert _token != empty(address)
    if _oracle != empty(address):
        assert extcall IOracle(_oracle).price(_token) > 0

    self.oracles[_token] = _oracle
    log SetPriceOracle(token=_token, oracle=_oracle)

@external
def set_token_converter(_token: address, _converter: address):
    """
    @notice Set a token converter
    @param _token Token address
    @param _converter Converter address
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.converters[_token] = _converter
    log SetTokenConverter(token=_token, converter=_converter)

@external
def set_reward_epoch_offset(_offset: uint256):
    """
    @notice Set the epoch offset at which rewards are deposited
    @param _offset Epoch offset
    @dev Can only be called by management
    """
    assert msg.sender == self.management

    self.reward_epoch_offset = _offset
    log SetRewardEpochOffset(offset=_offset)

@external
def set_recovery_parameters(_min: uint256, _max: uint256, _cooldown: uint256):
    """
    @notice Set the parameters for permissionless yETH recovery auctions
    @param _min Minimum auction lot size
    @param _max Maximum auction lot size. Set to zero to disable permissionless kicks
    @param _cooldown Minimum time in between kicks (seconds)
    @dev Can only be called by management
    """
    assert msg.sender == self.management
    assert _cooldown >= AUCTION_LENGTH
    assert _max > _min or _max == 0

    self.recovery_min_size = _min
    self.recovery_max_size = _max
    self.recovery_cooldown = _cooldown
    log SetRecoveryParameters(min=_min, max=_max, cooldown=_cooldown)

@external
def set_management(_management: address):
    """
    @notice Set the pending management address.
            Needs to be accepted by that account separately to transfer management over
    @param _management New pending management address
    """
    assert msg.sender == self.management

    self.pending_management = _management
    log PendingManagement(management=_management)

@external
def accept_management():
    """
    @notice Accept management role.
            Can only be called by account previously marked as pending by current management
    """
    assert msg.sender == self.pending_management

    self.pending_management = empty(address)
    self.management = msg.sender
    log SetManagement(management=msg.sender)

@internal
@view
def _period() -> uint256:
    return unsafe_div(block.timestamp - genesis, PERIOD_LENGTH)

@internal
def _budget(_i: uint256) -> uint256:
    assert not self.killed
    current: uint256 = staticcall token.balanceOf(self)
    increase: uint256 = current - self.last_balance
    self.last_balance = current
    sum_balance: uint256 = self.sum_balance + increase
    self.sum_balance = sum_balance

    return sum_balance * token_split[_i] // BPS_PRECISION

@internal
def _use_balance(_i: uint256, _amount: uint256):
    used: uint256 = self.used[_i] + _amount
    assert used <= self._budget(_i)

    self.last_balance -= _amount
    self.used[_i] = used
