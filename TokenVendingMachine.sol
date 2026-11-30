// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IERC20 {
    function transfer(address recipient, uint256 amount) external returns (bool);
    function balanceOf(address account) external view returns (uint256);
}

contract TokenVendingMachine {
    // --- Errors ---
    error Unauthorized();
    error InvalidAddress();
    error InvalidAmount();
    error InsufficientPayment();
    error OutOfTokens();
    error RefundFailed();
    error TokenTransferFailed();
    error NothingToWithdraw();
    error WithdrawalFailed();
    error InvalidCode();
    error CodeAlreadyUsed();
    error AlreadyClaimed();
    error InvalidSignature();

    // --- State Variables ---
    address public owner;
    address public pendingOwner;
    address public charityFoundation;
    IERC20 public immutable tokenToDispense;

    uint256 public pricePerToken;
    uint256 public tokensPerSale;
    uint256 public freeFollowerAmount;

    uint256 public totalTokensCreated;
    uint256 public totalTokensSold;
    uint256 public totalFreeClaimed;
    uint256 public totalDonationsCollected;

    mapping(address => bool) public hasClaimedFree;
    mapping(bytes32 => bool) public validClaimCodes;
    mapping(bytes32 => bool) public usedClaimCodes;
    mapping(address => uint256) public pendingWithdrawals;

    // --- Events ---
    event TokensPurchased(address indexed buyer, uint256 amountPaid, uint256 tokensReceived);
    event FollowerClaimed(address indexed follower, bytes32 indexed codeHash, uint256 tokensReceived);
    event ClaimCodeAdded(bytes32 indexed codeHash);
    event ClaimCodeRevoked(bytes32 indexed codeHash);
    event FundsQueued(address indexed recipient, uint256 amount);
    event FundsWithdrawn(address indexed recipient, uint256 amount);
    event TokensWithdrawn(address indexed to, uint256 amount);
    event ConfigUpdated(uint256 pricePerToken, uint256 tokensPerSale, uint256 freeFollowerAmount);
    event CharityFoundationUpdated(address indexed newCharityFoundation);
    event OwnershipTransferStarted(address indexed currentOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    constructor(
        address _tokenAddress,
        address _charityFoundation,
        uint256 _pricePerToken,
        uint256 _tokensPerSale,
        uint256 _freeFollowerAmount,
        uint256 _totalCreated
    ) {
        if (_tokenAddress == address(0) || _charityFoundation == address(0)) {
            revert InvalidAddress();
        }
        if (_tokensPerSale == 0) revert InvalidAmount();

        owner = msg.sender;
        charityFoundation = _charityFoundation;
        tokenToDispense = IERC20(_tokenAddress);
        pricePerToken = _pricePerToken;
        tokensPerSale = _tokensPerSale;
        freeFollowerAmount = _freeFollowerAmount;
        totalTokensCreated = _totalCreated;
    }

    // --- Admin Functions ---

    function addClaimCode(string calldata _code) external onlyOwner {
        bytes32 codeHash = keccak256(abi.encodePacked(_code));
        validClaimCodes[codeHash] = true;
        emit ClaimCodeAdded(codeHash);
    }

    function revokeClaimCode(bytes32 _codeHash) external onlyOwner {
        validClaimCodes[_codeHash] = false;
        emit ClaimCodeRevoked(_codeHash);
    }

    function updateConfig(
        uint256 _pricePerToken,
        uint256 _tokensPerSale,
        uint256 _freeFollowerAmount
    ) external onlyOwner {
        if (_tokensPerSale == 0) revert InvalidAmount();
        pricePerToken = _pricePerToken;
        tokensPerSale = _tokensPerSale;
        freeFollowerAmount = _freeFollowerAmount;
        emit ConfigUpdated(_pricePerToken, _tokensPerSale, _freeFollowerAmount);
    }

    function setCharityFoundation(address _newCharityFoundation) external onlyOwner {
        if (_newCharityFoundation == address(0)) revert InvalidAddress();
        charityFoundation = _newCharityFoundation;
        emit CharityFoundationUpdated(_newCharityFoundation);
    }

    function transferOwnership(address _newOwner) external onlyOwner {
        if (_newOwner == address(0)) revert InvalidAddress();
        pendingOwner = _newOwner;
        emit OwnershipTransferStarted(owner, _newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert Unauthorized();
        address previousOwner = owner;
        owner = pendingOwner;
        pendingOwner = address(0);
        emit OwnershipTransferred(previousOwner, owner);
    }

    /// @notice Withdraws accumulated Base ETH balance for `msg.sender` (owner or charityFoundation).
    function withdrawNative() external {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        // Effect before interaction
        pendingWithdrawals[msg.sender] = 0;

        (bool success, ) = payable(msg.sender).call{value: amount}("");
        if (!success) revert WithdrawalFailed();

        emit FundsWithdrawn(msg.sender, amount);
    }

    /// @notice Allows owner to recover unsold or excess ERC-20 tokens from the contract.
    function withdrawTokens(address _to, uint256 _amount) external onlyOwner {
        if (_to == address(0)) revert InvalidAddress();
        if (_amount == 0) revert InvalidAmount();
        if (tokenToDispense.balanceOf(address(this)) < _amount) revert OutOfTokens();

        bool success = tokenToDispense.transfer(_to, _amount);
        if (!success) revert TokenTransferFailed();

        emit TokensWithdrawn(_to, _amount);
    }

    // --- User Functions ---

    /// @notice Buys a fixed batch of tokens (`tokensPerSale`) for `pricePerToken` ETH on Base.
    /// Splits proceeds 90% to owner and 10% to charityFoundation via pull withdrawals.
    function buyTokens() external payable {
        // 1. Checks
        if (msg.value < pricePerToken) revert InsufficientPayment();
        if (tokenToDispense.balanceOf(address(this)) < tokensPerSale) revert OutOfTokens();

        uint256 excess = msg.value - pricePerToken;
        uint256 ownerCut = (pricePerToken * 90) / 100;
        uint256 foundationCut = pricePerToken - ownerCut;

        // 2. Effects (update all state before external calls)
        totalTokensSold += tokensPerSale;
        totalDonationsCollected += pricePerToken;
        pendingWithdrawals[owner] += ownerCut;
        pendingWithdrawals[charityFoundation] += foundationCut;

        emit FundsQueued(owner, ownerCut);
        emit FundsQueued(charityFoundation, foundationCut);

        // 3. Interactions (refund overpayment first, then transfer ERC-20)
        if (excess > 0) {
            (bool refundSuccess, ) = payable(msg.sender).call{value: excess}("");
            if (!refundSuccess) revert RefundFailed();
        }

        bool success = tokenToDispense.transfer(msg.sender, tokensPerSale);
        if (!success) revert TokenTransferFailed();

        emit TokensPurchased(msg.sender, pricePerToken, tokensPerSale);
    }

    /// @notice Claims free tokens using a promo code authorized by `owner` specifically for `msg.sender`.
    /// @param _code The promo code string.
    /// @param _signature 65-byte ECDSA signature from `owner` over keccak256(abi.encodePacked(msg.sender, codeHash, address(this), block.chainid)).
    function claimFreeTokens(string calldata _code, bytes calldata _signature) external {
        // 1. Checks
        if (freeFollowerAmount == 0) revert InvalidAmount();
        if (hasClaimedFree[msg.sender]) revert AlreadyClaimed();
        if (tokenToDispense.balanceOf(address(this)) < freeFollowerAmount) revert OutOfTokens();

        bytes32 codeHash = keccak256(abi.encodePacked(_code));
        if (!validClaimCodes[codeHash]) revert InvalidCode();
        if (usedClaimCodes[codeHash]) revert CodeAlreadyUsed();

        bytes32 payloadHash = keccak256(
            abi.encodePacked(msg.sender, codeHash, address(this), block.chainid)
        );
        bytes32 ethSignedMessageHash = _toEthSignedMessageHash(payloadHash);
        address signer = _recoverSigner(ethSignedMessageHash, _signature);
        if (signer != owner) revert InvalidSignature();

        // 2. Effects
        usedClaimCodes[codeHash] = true;
        hasClaimedFree[msg.sender] = true;
        totalFreeClaimed += freeFollowerAmount;

        // 3. Interactions
        bool success = tokenToDispense.transfer(msg.sender, freeFollowerAmount);
        if (!success) revert TokenTransferFailed();

        emit FollowerClaimed(msg.sender, codeHash, freeFollowerAmount);
    }

    // --- Internal Signature Helpers ---

    function _toEthSignedMessageHash(bytes32 _hash) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", _hash));
    }

    function _recoverSigner(bytes32 _ethSignedMessageHash, bytes calldata _sig)
        internal
        pure
        returns (address)
    {
        if (_sig.length != 65) revert InvalidSignature();

        bytes32 r;
        bytes32 s;
        uint8 v;

        assembly {
            r := calldataload(_sig.offset)
            s := calldataload(add(_sig.offset, 32))
            v := byte(0, calldataload(add(_sig.offset, 64)))
        }

        if (v < 27) v += 27;
        if (v != 27 && v != 28) revert InvalidSignature();

        // Reject malleable high-s signatures
        if (uint256(s) > 0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF5D576E7357A4501DDFE92F46681B20A0) {
            revert InvalidSignature();
        }

        address recovered = ecrecover(_ethSignedMessageHash, v, r, s);
        if (recovered == address(0)) revert InvalidSignature();
        return recovered;
    }
}
