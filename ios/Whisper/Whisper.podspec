Pod::Spec.new do |spec|
  spec.name = 'Whisper'
  spec.version = '1.9.6'
  spec.summary = 'whisper.cpp offline speech recognition (Metal)'
  spec.homepage = 'https://github.com/ggml-org/whisper.cpp'
  spec.author = 'ggml'
  spec.source = { :path => '.' }
  spec.license = { :type => 'MIT' }
  spec.ios.deployment_target = '15.1'
  # The xcframework ships its own module.modulemap declaring `framework module whisper`
  # and links Accelerate/Metal/Foundation, so Swift imports it as `import whisper`.
  spec.vendored_frameworks = 'whisper.xcframework'
  spec.static_framework = true
  spec.frameworks = 'Foundation', 'Metal', 'MetalKit', 'Accelerate'
  spec.libraries = 'c++'
end
