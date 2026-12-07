defmodule MingaAgent.Tools.SandboxBackend.Seccomp do
  @moduledoc """
  The seccomp filter that keeps a Linux sandboxed command from reaching Unix sockets.

  A network namespace hides TCP and UDP, but a Unix socket is a file, so a path such as the session D-Bus socket, `docker.sock` or X11's socket stays reachable through the read-only filesystem, and what answers it runs outside the sandbox (`systemd-run --user` starts an unconfined process). Claude Code's sandbox runtime (https://github.com/anthropic-experimental/sandbox-runtime) closes this with a seccomp filter on `socket(AF_UNIX, ...)`, and so does this module, with the same rules:

    * `socket()` with family `AF_UNIX` or `AF_VSOCK` fails with `EPERM`. (`socketpair()` stays allowed: it cannot name a path, so it reaches nothing outside.)
    * `io_uring_setup`, `io_uring_enter` and `io_uring_register` fail with `EPERM`, because an io_uring socket opcode would go around the `socket()` rule.
    * On x86-64 the x32 syscall ABI, and on any architecture a call made through a different ABI than the host's, fails too, because those use other syscall numbers.

  The filter is a classic BPF program in the byte layout `bwrap --seccomp FD` reads, so no helper binary or libseccomp is needed. It is generated here for x86-64 and aarch64. On any other architecture `unix_socket_filter/0` returns an error and the backend reports itself unavailable, so a missing filter is never silent.
  """

  # Classic BPF opcodes and `seccomp_data` offsets (`struct seccomp_data`: `nr` at 0, `arch` at 4, `args[0]` at 16).
  @ld_abs 0x20
  @jeq 0x15
  @jset 0x45
  @ret 0x06
  @ret_allow 0x7FFF0000
  @ret_eperm 0x00050001

  @af_unix 1
  @af_vsock 40
  @io_uring_syscalls [425, 426, 427]

  @type arch :: :x86_64 | :aarch64

  @doc "The filter as raw bytes, or an error naming an architecture it cannot protect."
  @spec unix_socket_filter() :: {:ok, binary()} | {:error, {:unsupported_arch, String.t()}}
  def unix_socket_filter do
    case host_arch() do
      {:ok, arch} -> {:ok, assemble(program(arch))}
      {:error, _reason} = error -> error
    end
  end

  @doc "True when this host's architecture has a filter."
  @spec supported?() :: boolean()
  def supported?, do: match?({:ok, _arch}, host_arch())

  @doc "Renders bytes as a `printf` format of octal escapes, so a POSIX shell can write them exactly (no byte is special)."
  @spec printf_format(binary()) :: String.t()
  def printf_format(bytes) do
    for <<byte <- bytes>>, into: "" do
      "\\" <> (byte |> Integer.to_string(8) |> String.pad_leading(3, "0"))
    end
  end

  @spec host_arch() :: {:ok, arch()} | {:error, {:unsupported_arch, String.t()}}
  defp host_arch do
    triple = :erlang.system_info(:system_architecture) |> List.to_string()

    cond do
      String.starts_with?(triple, "x86_64") -> {:ok, :x86_64}
      String.starts_with?(triple, "aarch64") -> {:ok, :aarch64}
      true -> {:error, {:unsupported_arch, triple}}
    end
  end

  # The program, as instructions with symbolic jump targets. `:next` falls through to the following instruction.
  @spec program(arch()) :: [term()]
  defp program(arch) do
    [
      {:ld, 4},
      {:jeq, audit_arch(arch), :next, :deny},
      {:ld, 0}
    ] ++
      x32_guard(arch) ++
      [{:jeq, socket_nr(arch), :socket, :next}] ++
      Enum.map(@io_uring_syscalls, &{:jeq, &1, :deny, :next}) ++
      [{:ret, @ret_allow}] ++
      [
        {:label, :socket},
        {:ld, 16},
        {:jeq, @af_unix, :deny, :next},
        {:jeq, @af_vsock, :deny, :allow},
        {:label, :allow},
        {:ret, @ret_allow},
        {:label, :deny},
        {:ret, @ret_eperm}
      ]
  end

  @spec x32_guard(arch()) :: [term()]
  defp x32_guard(:x86_64), do: [{:jset, 0x40000000, :deny, :next}]
  defp x32_guard(:aarch64), do: []

  @spec audit_arch(arch()) :: non_neg_integer()
  defp audit_arch(:x86_64), do: 0xC000003E
  defp audit_arch(:aarch64), do: 0xC00000B7

  @spec socket_nr(arch()) :: non_neg_integer()
  defp socket_nr(:x86_64), do: 41
  defp socket_nr(:aarch64), do: 198

  # Resolves labels to relative jump offsets and encodes each instruction as `struct sock_filter` (little endian on
  # both supported architectures).
  @spec assemble([term()]) :: binary()
  defp assemble(items) do
    {instructions, labels} =
      Enum.reduce(items, {[], %{}}, fn
        {:label, name}, {acc, labels} -> {acc, Map.put(labels, name, length(acc))}
        instruction, {acc, labels} -> {[instruction | acc], labels}
      end)

    instructions
    |> Enum.reverse()
    |> Enum.with_index()
    |> Enum.map(fn {instruction, index} -> encode(instruction, index, labels) end)
    |> IO.iodata_to_binary()
  end

  @spec encode(term(), non_neg_integer(), %{atom() => non_neg_integer()}) :: binary()
  defp encode({:ld, offset}, _index, _labels), do: <<@ld_abs::little-16, 0, 0, offset::little-32>>
  defp encode({:ret, value}, _index, _labels), do: <<@ret::little-16, 0, 0, value::little-32>>

  defp encode({:jeq, k, on_true, on_false}, index, labels),
    do: branch(@jeq, k, jump(on_true, index, labels), jump(on_false, index, labels))

  defp encode({:jset, k, on_true, on_false}, index, labels),
    do: branch(@jset, k, jump(on_true, index, labels), jump(on_false, index, labels))

  @spec branch(non_neg_integer(), non_neg_integer(), 0..255, 0..255) :: binary()
  defp branch(code, k, jt, jf), do: <<code::little-16, jt, jf, k::little-32>>

  @spec jump(atom(), non_neg_integer(), %{atom() => non_neg_integer()}) :: 0..255
  defp jump(:next, _index, _labels), do: 0
  defp jump(label, index, labels), do: Map.fetch!(labels, label) - index - 1
end
