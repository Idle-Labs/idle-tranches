# Transferring a queued withdrawal

The holder of a queued withdrawal can call `transferWithdrawClaim(epoch, recipient)`
on the epoch queue to transfer their entire withdrawal for that epoch. Use the
queue epoch recorded at submission, which is `strategy.epochNumber() + 1` at
that time. Both wallets must pass the vault's eligibility check.

- **Before the manager processes withdrawal requests**, the recipient can call
  `deleteWithdrawRequest(epoch)` to recover the tranche tokens, or leave the
  request in the queue.
- **After the manager processes withdrawal requests**, the tranche tokens have
  been burned. The transfer assigns the right to the underlying payout. Once
  the manager calls `processWithdrawalClaims(epoch)`, the recipient can collect
  with `claimWithdrawRequest(epoch)`.

The queue adds the transferred tranche units to the recipient's existing balance
for that epoch and emits `WithdrawClaimTransferred`. The parties arrange any
payment for the transfer separately. A claim settled at a zero price can only
be cleared.
