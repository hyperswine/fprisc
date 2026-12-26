# Same task shape as bench/sol-train-adam.sol: batch 256, k -> 2k -> k/2, 24 full-batch Adam steps, MSE, FP32.
# Timed like Sol's fit: host tensors in, 24 updates, parameters back on the host.
import sys, time, statistics, torch
dev = sys.argv[1] if len(sys.argv) > 1 else "cpu"
if dev == "dml":
    import torch_directml; device = torch_directml.device()
else: device = torch.device(dev)
def sync():
    if dev == "cuda": torch.cuda.synchronize()
print("torch", torch.__version__, "device", dev, "threads", torch.get_num_threads())
for k, op in ((128, "relu"), (256, "tanh"), (512, "relu")):
    h, n = 2 * k, k // 2
    g = torch.Generator().manual_seed(1777)
    x = torch.rand(256, k, generator=g) * 2 - 1; y = 0.5 * (x[:, 0::2] + x[:, 1::2])
    w0 = (torch.rand(k, h, generator=g) * 2 - 1) * 0.05; v0 = (torch.rand(h, n, generator=g) * 2 - 1) * 0.04
    act = torch.relu if op == "relu" else torch.tanh
    times = []
    for trial in range(8):
        t = time.perf_counter()
        xd, yd = x.to(device), y.to(device)
        w = w0.clone().to(device).requires_grad_(); v = v0.clone().to(device).requires_grad_()
        b = torch.zeros(h, device=device, requires_grad=True); c = torch.zeros(n, device=device, requires_grad=True)
        opt = torch.optim.Adam([w, b, v, c], lr=0.002)
        for _ in range(24):
            opt.zero_grad(set_to_none=True)
            loss = ((act(xd @ w + b) @ v + c - yd) ** 2).mean()
            loss.backward(); opt.step()
        out = [p.detach().cpu() for p in (w, b, v, c)]; sync()
        times.append((time.perf_counter() - t) * 1000)
    final = ((act(x @ out[0] + out[1]) @ out[2] + out[3] - y) ** 2).mean().item()
    print(f"TORCH,{k},{op},first_ms={times[0]:.2f},median_ms={statistics.median(times[1:]):.3f},min_ms={min(times[1:]):.3f},final_mse={final:.5f}")
