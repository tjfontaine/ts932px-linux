# Usage on the box: drgn -q -s /tmp/vmlinux ts-eth-drgn.py eth1        (live, /proc/kcore)
#                  drgn -q -c <crash dir>/vmcore -s /tmp/vmlinux ts-eth-drgn.py eth1
# vmlinux: xz -dc /run/ts/state/debug/vmlinux-<image>.xz > /tmp/vmlinux
# drgn on /proc/kcore (or a vmcore): al_eth eth1 software state, NAPI, IRQ/MSI descriptors.
# Reads kernel RAM only; never dereferences __iomem (device registers).
from drgn import cast
from drgn.helpers.linux.net import netdev_get_by_name, netdev_priv
from drgn.helpers.linux.mapletree import mtree_load
def irq_to_desc(prog, irq):
    v = mtree_load(prog["sparse_irqs"].address_of_(), irq)
    return cast("struct irq_desc *", v) if v else None
import sys
name = sys.argv[1] if len(sys.argv) > 1 else "eth1"
nd = netdev_get_by_name(prog, name)
a = cast("struct al_eth_adapter *", netdev_priv(nd))
print(f"{name}: flags={nd.flags.value_():#x} state={nd.state.value_():#x} operstate={nd.operstate.value_()} "
      f"adapter.flags={a.flags.value_():#x} int_mode={a.int_mode.value_()} irq_vecs={a.irq_vecs.value_()} "
      f"rxq={a.num_rx_queues.value_()} txq={a.num_tx_queues.value_()}")
for kind in ("rx_ring", "tx_ring"):
    n = a.num_rx_queues.value_() if kind == "rx_ring" else a.num_tx_queues.value_()
    for i in range(n):
        r = getattr(a, kind)[i]; q = r.dma_q
        extra = ""
        if q:
            for f in ("next_desc_idx", "desc_ring_id", "next_cdesc_idx", "comp_head_idx", "status", "flags", "size", "qid"):
                try: extra += f" {f}={getattr(q, f).value_()}"
                except Exception: pass
        print(f"  {kind}[{i}] next_to_use={r.next_to_use.value_()} next_to_clean={r.next_to_clean.value_()} unmask_val={r.unmask_val.value_():#x}{extra}")
for i in range(2 * a.num_rx_queues.value_()):
    nap = a.al_napi[i].napi
    print(f"  napi[{i}] qid={a.al_napi[i].qid.value_()} state={nap.state.value_():#x} weight={nap.weight.value_()}")
for i in range(a.irq_vecs.value_()):
    t = a.irq_tbl[i]; v = t.vector.value_()
    d = irq_to_desc(prog, v)
    s = f"  irq_tbl[{i}] vec={v} requested={t.requested.value_()} name={t.name.string_().decode()}"
    if d:
        s += f" depth={d.depth.value_()} state_use={d.irq_data.common.state_use_accessors.value_():#x}"
        m = d.irq_data.common.msi_desc
        if m:
            msg = m.msg
            s += f" msi addr={msg.address_hi.value_():#x}:{msg.address_lo.value_():#x} data={msg.data.value_():#x}"
            try: s += f" masked={m.pci.msix_ctrl.value_():#x}"
            except Exception: pass
    print(s)
