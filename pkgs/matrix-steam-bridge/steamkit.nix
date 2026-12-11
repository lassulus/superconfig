{
  buildDotnetModule,
  dotnetCorePackages,
  protobuf,
  grpc,
  matrix-steam-bridge,
}:

# The SteamKit2 gRPC service of matrix-steam-bridge, which the Go bridge
# starts itself (steam_bridge_path) and talks to over gRPC.
buildDotnetModule {
  pname = "matrix-steam-bridge-steamkit";
  inherit (matrix-steam-bridge) version src meta;

  # Upstream listens on 0.0.0.0:50051 unconditionally; this listens on the
  # unix socket from steam_bridge_address (unix:<path>) when it is one.
  patches = [ ./steamkit-unix-socket.patch ];

  projectFile = "SteamBridge/SteamBridge.csproj";
  nugetDeps = ./deps.json;
  dotnet-sdk = dotnetCorePackages.sdk_10_0;
  dotnet-runtime = dotnetCorePackages.aspnetcore_10_0;

  # Grpc.Tools' bundled protoc and plugin are not runnable in the sandbox
  env = {
    Protobuf_ProtocFullPath = "${protobuf}/bin/protoc";
    gRPC_PluginFullPath = "${grpc}/bin/grpc_csharp_plugin";
  };

  executables = [ "SteamBridge" ];
  # the name the Go bridge runs from steam_bridge_path
  postFixup = ''
    mv $out/bin/SteamBridge $out/bin/steamkit-service
  '';
}
