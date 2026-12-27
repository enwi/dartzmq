Pod::Spec.new do |s|
  s.name             = 'dartzmq'
  s.version          = '1.0.0'
  s.summary          = 'A simple dart zeromq implementation/wrapper around the libzmq C++ library'
  s.description      = <<-DESC
A simple dart zeromq implementation/wrapper around the libzmq C++ library.
                       DESC
  s.homepage         = 'https://github.com/enwi/dartzmq'
  s.license          = { :file => '../LICENSE' }
  s.author           = { 'wirmo' => 'contact@wirmo.de' }

  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform         = :ios, '13.0'
  s.swift_version    = '5.0'

  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    # The archives of the XCFramework shared with the Swift package in dartzmq/
    'OTHER_LDFLAGS' => "$(inherited) -force_load $(PODS_TARGET_SRCROOT)/dartzmq/Frameworks/libzmq.xcframework/ios-arm64/libzmq.a -lstdc++",
    'OTHER_LDFLAGS[sdk=iphonesimulator*]' => "$(inherited) -force_load $(PODS_TARGET_SRCROOT)/dartzmq/Frameworks/libzmq.xcframework/ios-arm64_x86_64-simulator/libzmq.a -lstdc++"
  }

end
