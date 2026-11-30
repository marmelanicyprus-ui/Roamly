Pod::Spec.new do |s|
  s.name             = 'roamly_net'
  s.version          = '0.1.0'
  s.summary          = 'Roamly offline: обмен рядом iPhone ↔ iPhone (Multipeer Connectivity).'
  s.homepage         = 'https://github.com/marmelanicyprus-ui/Roamly'
  s.license          = { :type => 'Proprietary' }
  s.author           = { 'Roamly' => 'dev@roamly.invalid' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.frameworks       = 'MultipeerConnectivity'
  s.platform         = :ios, '13.0'
  s.swift_version    = '5.0'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
