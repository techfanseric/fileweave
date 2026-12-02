package me.zhanghai.android.files.viewer.image

import android.os.Bundle
import android.view.LayoutInflater
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import android.widget.TextView
import androidx.fragment.app.Fragment
import kotlinx.parcelize.Parcelize
import me.zhanghai.android.files.R
import me.zhanghai.android.files.databinding.FilePropertiesDialogBinding
import me.zhanghai.android.files.file.FileItem
import me.zhanghai.android.files.filelist.name
import me.zhanghai.android.files.fileproperties.FilePropertiesFileViewModel
import me.zhanghai.android.files.fileproperties.basic.FilePropertiesBasicTabFragment
import me.zhanghai.android.files.fileproperties.image.FilePropertiesImageTabFragment
import me.zhanghai.android.files.ui.TabFragmentPagerAdapter
import me.zhanghai.android.files.util.ParcelableArgs
import me.zhanghai.android.files.util.args
import me.zhanghai.android.files.util.putArgs
import me.zhanghai.android.files.util.viewModels

/** Reuses the existing basic and EXIF property readers, scoped to this dismissible sheet. */
class ImagePropertiesSheet : Fragment() {
    private val args by args<Args>()
    private val viewModel by viewModels { { FilePropertiesFileViewModel(args.file) } }
    private lateinit var binding: FilePropertiesDialogBinding

    override fun onCreateView(inflater: LayoutInflater, container: ViewGroup?, state: Bundle?): View {
        binding = FilePropertiesDialogBinding.inflate(inflater, container, false)
        val context = requireContext()
        val padding = (16 * resources.displayMetrics.density).toInt()
        return LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                (resources.displayMetrics.heightPixels * .65f).toInt())
            addView(TextView(context).apply {
                text = getString(R.string.file_properties_title_format, args.file.name)
                setTextAppearance(com.google.android.material.R.style.TextAppearance_MaterialComponents_Subtitle1)
                setPadding(padding, padding, padding, padding)
                maxLines = 2
            })
            addView(binding.root, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f))
        }
    }

    override fun onViewCreated(view: View, state: Bundle?) {
        super.onViewCreated(view, state)
        viewModel.fileLiveData
        val tabs = arrayOf<Pair<String, () -> Fragment>>(
            getString(R.string.file_properties_basic) to { FilePropertiesBasicTabFragment() },
            getString(R.string.file_properties_image) to {
                FilePropertiesImageTabFragment().putArgs(
                    FilePropertiesImageTabFragment.Args(args.file.path, args.file.mimeType))
            })
        binding.viewPager.adapter = TabFragmentPagerAdapter(childFragmentManager, *tabs)
        binding.viewPager.offscreenPageLimit = 1
        binding.tabLayout.setupWithViewPager(binding.viewPager)
    }

    @Parcelize
    class Args(val file: FileItem) : ParcelableArgs
}
