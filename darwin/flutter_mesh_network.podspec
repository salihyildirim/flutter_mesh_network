#
# CocoaPods spec. With `sharedDarwinSource: true` Flutter looks for this file
# in `darwin/`; Swift Package Manager builds use `darwin/flutter_mesh_network/Package.swift`.
# Run `pod lib lint flutter_mesh_network.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'flutter_mesh_network'
  s.version          = '0.2.0'
  s.summary          = 'Offline mesh networking for Flutter over Bluetooth LE and MultipeerConnectivity.'
  s.description      = <<-DESC
Offline mesh networking for Flutter: encrypted device-to-device messaging over
Bluetooth LE (CoreBluetooth peripheral + central) and, optionally,
MultipeerConnectivity. No internet or cellular infrastructure required.
                       DESC
  s.homepage         = 'https://github.com/salihyildirim/flutter_mesh_network'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'Salih Yildirim' => 'salihyildirimce@gmail.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'flutter_mesh_network/Sources/flutter_mesh_network/**/*.swift'
  s.resource_bundles = {
    'flutter_mesh_network_privacy' => ['flutter_mesh_network/Sources/flutter_mesh_network/Resources/PrivacyInfo.xcprivacy']
  }
  s.dependency 'Flutter'
  s.platform = :ios, '13.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.swift_version = '5.0'
end
